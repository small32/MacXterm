import Foundation

/// 通过系统 `/usr/bin/ssh -s <host> sftp` 子进程收发 SFTP v3 帧。
/// 用于纯 Swift 路径尚不能处理的认证方式（如非 aes256-ctr 的 bcrypt 加密私钥），以及显式指定的系统回退方案。
/// 口令只经 SystemSSHSupport 的 askpass 一次性 socket 传递，主机密钥由临时 known_hosts 严格校验。
final class SystemSSHSftpTransport: @unchecked Sendable {
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    /// 所有管道写入（含关闭写端）都在该串行队列执行，避免阻塞调用方或与关闭并发。
    private let writeQueue = DispatchQueue(label: "MacXterm.SystemSSHSftp.write")
    private var buffer = Data()
    private var pending: [UInt32: CheckedContinuation<SFTPResponse, Error>] = [:]
    private var versionWaiter: CheckedContinuation<Void, Error>?
    private var versionReceived = false
    private var closed = false
    private var failure: Error?
    private var diagnostics = Data()
    private var knownHostsURL: URL?
    private var tempConfigURL: URL?
    private var askpassCleanup: (() -> Void)?

    init(config: SSHConfig, hostKeys: [HostKeyLine],
         material: SystemSSHSupport.SystemSSHHostKeyMaterial? = nil) throws {
        guard let plan = SystemSSHSupport.systemSSHAuthentication(for: config.authMethod) else {
            throw SSHError.invalidConfig("该认证方式不使用系统 SSH")
        }
        try SystemSSHSupport.validateConfig(config)
        let effectiveKeys = material?.flatKeys ?? hostKeys
        guard !effectiveKeys.isEmpty else { throw SSHError.hostKeyRejected }
        let knownHosts: URL
        if let material {
            knownHosts = material.knownHostsURL
            tempConfigURL = material.tempConfigURL
        } else {
            knownHosts = try SystemSSHSupport.makeTemporaryKnownHosts(hostKeys: effectiveKeys, host: config.host, port: config.port)
        }
        knownHostsURL = knownHosts
        var environment = SystemSSHSupport.makeLaunchEnvironment(config: config, plan: plan)
        if case .agent = plan, environment["SSH_AUTH_SOCK"] == nil {
            cleanupResources()
            throw SSHError.authenticationFailed("ssh-agent 不可用：未设置 SSH_AUTH_SOCK")
        }
        if plan.needsAskpass, let passphrase = plan.passphrase {
            do {
                let channel = try SystemSSHSupport.askpassLaunchEnvironment(passphrase: passphrase)
                askpassCleanup = channel.cleanup
                for (key, value) in channel.env { environment[key] = value }
            } catch {
                cleanupResources()
                throw error
            }
        }
        let arguments: [String]
        do {
            arguments = try SystemSSHSupport.makeSFTPArguments(config: config, knownHostsURL: knownHosts, plan: plan,
                                                               resolved: material?.resolved, configFileURL: material?.tempConfigURL)
        } catch {
            cleanupResources()
            throw error
        }
        process.executableURL = URL(fileURLWithPath: SystemSSHSupport.sshExecutable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let outHandle = stdoutPipe.fileHandleForReading
        let errHandle = stderrPipe.fileHandleForReading
        outHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                self.handleOutputClosed()
            } else {
                self.receive(data)
            }
        }
        errHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.lock.lock()
            if self.diagnostics.count < 32 * 1024 {
                self.diagnostics.append(data.prefix(32 * 1024 - self.diagnostics.count))
            }
            self.lock.unlock()
        }
        process.terminationHandler = { [weak self] finished in
            self?.handleTermination(finished.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            outHandle.readabilityHandler = nil
            errHandle.readabilityHandler = nil
            cleanupResources()
            throw SSHError.connectFailed("无法启动系统 ssh：\(error.localizedDescription)")
        }
    }

    deinit { close() }

    func waitVersion() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if versionReceived {
                lock.unlock()
                continuation.resume()
                return
            }
            if let failure {
                lock.unlock()
                continuation.resume(throwing: failure)
                return
            }
            if closed {
                lock.unlock()
                continuation.resume(throwing: SSHError.channelFailed("sftp 子进程已关闭"))
                return
            }
            versionWaiter = continuation
            lock.unlock()
        }
    }

    func request(id: UInt32, frame: Data) async throws -> SFTPResponse {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SFTPResponse, Error>) in
            lock.lock()
            if let failure {
                lock.unlock()
                continuation.resume(throwing: failure)
                return
            }
            if closed {
                lock.unlock()
                continuation.resume(throwing: SSHError.channelFailed("sftp 子进程已关闭"))
                return
            }
            pending[id] = continuation
            lock.unlock()
            // 写入可能因管道背压阻塞：放到串行队列异步执行。continuation 只能由 pending 字典的移除者恢复：
            // abandon / failAll / 写入失败三者都在锁内 removeValue，保证不会 double-resume。
            writeQueue.async { [weak self] in
                guard let self else { return }
                do {
                    try self.write(frame)
                } catch {
                    self.failRequest(id: id, error: error)
                }
            }
        }
    }

    /// 发送不等待响应的帧（如 SSH_FXP_INIT）；小帧同步写入，错误直接抛给调用方。
    func send(_ frame: Data) throws {
        try writeQueue.sync { try write(frame) }
    }

    private func failRequest(id: UInt32, error: Error) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    /// 调用方超时或取消后丢弃等待：迟到响应到达时不再恢复任何 continuation。
    func abandon(id: UInt32) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    func close() {
        lock.lock()
        let wasClosed = closed
        closed = true
        let version = versionWaiter
        versionWaiter = nil
        let all = pending
        pending.removeAll()
        let error: Error = failure ?? SSHError.channelFailed("sftp 连接已关闭")
        lock.unlock()
        if !wasClosed {
            version?.resume(throwing: error)
            for (_, continuation) in all { continuation.resume(throwing: error) }
            let stdinHandle = stdinPipe.fileHandleForWriting
            writeQueue.async { try? stdinHandle.close() }
            if process.isRunning { process.terminate() }
        }
        cleanupResources()
    }

    private func write(_ data: Data) throws {
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: data)
        } catch {
            throw SSHError.channelFailed("写入 sftp 子进程失败：\(error.localizedDescription)")
        }
    }

    private func receive(_ data: Data) {
        var version: CheckedContinuation<Void, Error>?
        var resolved: [(CheckedContinuation<SFTPResponse, Error>, SFTPResponse)] = []
        var parseError: Error?
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        buffer.append(data)
        while let (frame, consumed) = SFTPWire.decodeFrame(from: buffer) {
            buffer.removeFirst(consumed)
            do {
                let response = try SFTPResponse.decode(frame)
                switch response {
                case .version:
                    if !versionReceived {
                        versionReceived = true
                        version = versionWaiter
                        versionWaiter = nil
                    }
                case .status(let id, _, _), .handle(let id, _), .data(let id, _), .name(let id, _), .attrs(let id, _):
                    if let continuation = pending.removeValue(forKey: id) {
                        resolved.append((continuation, response))
                    }
                }
            } catch {
                parseError = error
                buffer.removeAll()
                break
            }
        }
        lock.unlock()
        version?.resume()
        for (continuation, response) in resolved { continuation.resume(returning: response) }
        if let parseError {
            failAll(SftpError.protocolError("无法解析 sftp 响应：\(parseError)"))
        }
    }

    private func handleOutputClosed() {
        // stdout EOF 通常紧跟进程退出；错误分类留给 terminationHandler（它持有完整 stderr 诊断，
        // 可区分认证失败与主机密钥拒绝）。若进程异常地未退出，由请求/版本协商超时兜底。
    }

    private func handleTermination(_ status: Int32) {
        let detail = diagnosticText()
        let mapped = SystemSSHSupport.mapSSHExit(exitStatus: status, diagnostics: detail)
        failAll(mapped ?? SSHError.channelFailed(detail.isEmpty ? "sftp 子进程已退出（状态码 \(status)）" : "sftp 子进程已退出：\(detail)"))
        cleanupResources()
    }

    private func diagnosticText() -> String {
        lock.lock()
        let data = diagnostics
        lock.unlock()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func failAll(_ error: Error) {
        lock.lock()
        if failure == nil { failure = error }
        closed = true
        let version = versionWaiter
        versionWaiter = nil
        let all = pending
        pending.removeAll()
        lock.unlock()
        version?.resume(throwing: error)
        for (_, continuation) in all { continuation.resume(throwing: error) }
    }

    private func cleanupResources() {
        lock.lock()
        let known = knownHostsURL
        knownHostsURL = nil
        if let url = tempConfigURL { SSHConfigWhitelist.removeTemporaryConfig(url); tempConfigURL = nil }
        let askpass = askpassCleanup
        askpassCleanup = nil
        lock.unlock()
        askpass?()
        if let known { SystemSSHSupport.removeTemporaryKnownHosts(known) }
    }
}
