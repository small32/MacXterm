import Foundation
import Darwin

/// 使用系统 `/usr/bin/ssh` 的交互式 Shell 会话（PTY）。
/// 接口与 `SSHSession` 对齐：onOutput/onExit/write/data/resize/close/start/isRunning/exitStatus。
/// 认证凭据只通过 argv 中的私钥路径、agent socket 环境或 askpass socket 传递；口令不进入参数、环境变量值、日志或临时文件。
public final class SystemSSHSession: @unchecked Sendable {
    private final class FDBox {
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        deinit { Darwin.close(fd) }
    }

    private let config: SSHConfig
    private let plan: SystemSSHAuthPlan
    private let hostKeys: [HostKeyLine]
    private let material: SystemSSHSupport.SystemSSHHostKeyMaterial?
    private var tempConfigURL: URL?
    private let queue = DispatchQueue(label: "macxterm.system-ssh", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()

    private var outputHandler: ((Data) -> Void)?
    private var exitHandler: ((Int32?) -> Void)?

    private var master: FDBox?
    private var stderrBox: FDBox?
    private var readSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var processSource: DispatchSourceProcess?
    private var pending = Data()
    private var diagnostics = Data()
    private var stderrLineBuffer: [UInt8] = []
    private var lastStderrByteWasCR = false

    private var childPID: pid_t?
    private var startedFlag = false
    private var runningFlag = false
    private var finishedFlag = false
    private var exitStatusValue: Int32?
    private var exitErrorValue: SSHError?
    private var authenticatedFlag = false
    private var tempKnownHostsURL: URL?
    private var askpassCleanup: (() -> Void)?

    /// hostKeys 必须已经由调用方通过 HostKeyConfirmation 确认；start 会写入 0600 临时 known_hosts 并在结束/失败时删除。
    public convenience init(config: SSHConfig, hostKeys: [HostKeyLine],
                            material: SystemSSHSupport.SystemSSHHostKeyMaterial? = nil) throws {
        guard let plan = SystemSSHSupport.systemSSHAuthentication(for: config.authMethod) else {
            throw SSHError.invalidConfig("该认证方式不使用系统 SSH")
        }
        try self.init(config: config, hostKeys: hostKeys, material: material, plan: plan)
    }

    init(config: SSHConfig, hostKeys: [HostKeyLine],
         material: SystemSSHSupport.SystemSSHHostKeyMaterial?, plan: SystemSSHAuthPlan) throws {
        try SystemSSHSupport.validateConfig(config)
        let effectiveKeys = material?.flatKeys ?? hostKeys
        guard !effectiveKeys.isEmpty else { throw SSHError.hostKeyRejected }
        self.config = config
        self.plan = plan
        self.hostKeys = effectiveKeys
        self.material = material
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        if let pid = childPID {
            kill(pid, SIGKILL)
            _ = waitpid(pid, nil, WNOHANG)
        }
        if let url = tempKnownHostsURL {
            try? FileManager.default.removeItem(at: url)
        }
        if let url = tempConfigURL { SSHConfigWhitelist.removeTemporaryConfig(url) }
        askpassCleanup?()
    }

    // MARK: - 回调与状态

    public var onOutput: ((Data) -> Void)? {
        get { synchronized { outputHandler } }
        set { synchronized { outputHandler = newValue } }
    }

    public var onExit: ((Int32?) -> Void)? {
        get { synchronized { exitHandler } }
        set { synchronized { exitHandler = newValue } }
    }

    public var isRunning: Bool { synchronized { runningFlag } }
    public var isStarted: Bool { synchronized { startedFlag } }
    public var exitStatus: Int32? { synchronized { exitStatusValue } }
    /// 是否已从 ssh -v 的 stderr 中观察到 "Authenticated to ..." 标记（认证完成，进入交互会话阶段）。
    public var isAuthenticated: Bool { synchronized { authenticatedFlag } }
    /// 按 ssh 退出码与 stderr 诊断映射的错误；退出码 0 或远端命令自身的非 255 退出码为 nil。
    public var exitError: SSHError? { synchronized { exitErrorValue } }
    public var processIdentifier: pid_t? { synchronized { childPID } }

    private func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return try body() }
        return try queue.sync(execute: body)
    }

    // MARK: - 启动

    public func start(cols: UInt16 = 120, rows: UInt16 = 32) throws {
        try synchronized {
            try startLocked(cols: cols, rows: rows)
        }
    }

    private func startLocked(cols: UInt16, rows: UInt16) throws {
        guard !startedFlag else { throw SSHError.channelFailed("会话已启动") }
        guard !finishedFlag else { throw SSHError.channelFailed("会话已结束") }

        let knownHostsURL: URL
        if let material {
            knownHostsURL = material.knownHostsURL
            tempConfigURL = material.tempConfigURL
            // material 的 known_hosts 同样由会话负责清理：启动失败与结束时一并删除，避免每次连接泄漏临时文件。
            tempKnownHostsURL = material.knownHostsURL
        } else {
            knownHostsURL = try SystemSSHSupport.makeTemporaryKnownHosts(hostKeys: hostKeys, host: config.host, port: config.port)
            tempKnownHostsURL = knownHostsURL
        }

        var environment = SystemSSHSupport.makeLaunchEnvironment(config: config, plan: plan)
        if case .agent = plan, environment["SSH_AUTH_SOCK"] == nil {
            removeTempKnownHostsLocked()
            throw SSHError.authenticationFailed("ssh-agent 不可用：未设置 SSH_AUTH_SOCK")
        }

        if plan.needsAskpass, let passphrase = plan.passphrase {
            do {
                let channel = try SystemSSHSupport.askpassLaunchEnvironment(passphrase: passphrase)
                askpassCleanup = channel.cleanup
                for (key, value) in channel.env {
                    environment[key] = value
                }
            } catch {
                removeTempKnownHostsLocked()
                throw error
            }
        }

        let arguments: [String]
        do {
            arguments = try SystemSSHSupport.makeTerminalArguments(config: config, knownHostsURL: knownHostsURL, plan: plan,
                                                                   resolved: material?.resolved, configFileURL: material?.tempConfigURL)
        } catch {
            askpassCleanup?()
            askpassCleanup = nil
            removeTempKnownHostsLocked()
            throw error
        }

        let argvStrings = [SystemSSHSupport.sshExecutable] + arguments
        let argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var errFDs: [Int32] = [-1, -1]
        guard pipe(&errFDs) == 0 else {
            let code = errno
            askpassCleanup?()
            askpassCleanup = nil
            removeTempKnownHostsLocked()
            throw SSHError.connectFailed("创建 stderr 管道失败：\(SystemSSHSupport.posixErrorMessage(code))")
        }
        let stderrReadFD = errFDs[0]
        let stderrWriteFD = errFDs[1]
        guard fcntl(stderrReadFD, F_SETFD, FD_CLOEXEC) == 0, fcntl(stderrWriteFD, F_SETFD, FD_CLOEXEC) == 0 else {
            let code = errno
            Darwin.close(stderrReadFD)
            Darwin.close(stderrWriteFD)
            askpassCleanup?()
            askpassCleanup = nil
            removeTempKnownHostsLocked()
            throw SSHError.connectFailed("设置 stderr 管道失败：\(SystemSSHSupport.posixErrorMessage(code))")
        }

        var masterFD: Int32 = -1
        var ws = winsize(ws_row: max(1, rows), ws_col: max(1, cols), ws_xpixel: 0, ws_ypixel: 0)
        let sshPath = SystemSSHSupport.sshExecutable
        let closeLimit: Int32 = min(Int32(getdtablesize()), 4096)
        let pid = sshPath.withCString { path in
            argv.withUnsafeBufferPointer { args in
                envp.withUnsafeBufferPointer { variables in
                    let result = forkpty(&masterFD, nil, nil, &ws)
                    if result == 0 {
                        // 子进程只做 async-signal-safe 调用，不分配内存、不触碰 Foundation；askpass 经环境变量中的 socket 路径通信，不依赖继承 fd。
                        if dup2(stderrWriteFD, STDERR_FILENO) < 0 { _exit(126) }
                        var fd: Int32 = 3
                        while fd < closeLimit {
                            _ = Darwin.close(fd)
                            fd += 1
                        }
                        _ = execve(path, args.baseAddress!, variables.baseAddress!)
                        _exit(127)
                    }
                    return result
                }
            }
        }
        let forkErrno = errno
        Darwin.close(stderrWriteFD)

        guard pid > 0 else {
            Darwin.close(stderrReadFD)
            if masterFD >= 0 { Darwin.close(masterFD) }
            askpassCleanup?()
            askpassCleanup = nil
            removeTempKnownHostsLocked()
            throw SSHError.connectFailed("无法启动系统 SSH：\(SystemSSHSupport.posixErrorMessage(forkErrno))")
        }

        guard fcntl(masterFD, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(masterFD, F_SETFL, O_NONBLOCK) == 0,
              fcntl(masterFD, F_SETNOSIGPIPE, 1) == 0,
              fcntl(stderrReadFD, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(stderrReadFD, F_SETFL, O_NONBLOCK) == 0 else {
            let code = errno
            kill(pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            Darwin.close(masterFD)
            Darwin.close(stderrReadFD)
            askpassCleanup?()
            askpassCleanup = nil
            removeTempKnownHostsLocked()
            throw SSHError.connectFailed("初始化系统 SSH 会话失败：\(SystemSSHSupport.posixErrorMessage(code))")
        }

        let masterBox = FDBox(masterFD)
        let errBox = FDBox(stderrReadFD)
        self.master = masterBox
        self.stderrBox = errBox
        self.childPID = pid
        self.startedFlag = true
        self.runningFlag = true

        let reader = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
        reader.setEventHandler { [weak self] in
            guard let self, self.master === masterBox else { return }
            self.readMasterLocked(masterBox, limit: 65536)
        }
        reader.setCancelHandler { withExtendedLifetime(masterBox) {} }
        readSource = reader
        reader.resume()

        let errReader = DispatchSource.makeReadSource(fileDescriptor: stderrReadFD, queue: queue)
        errReader.setEventHandler { [weak self] in
            guard let self, self.stderrBox === errBox else { return }
            self.readStderrLocked(errBox, limit: 65536)
        }
        errReader.setCancelHandler { withExtendedLifetime(errBox) {} }
        stderrSource = errReader
        errReader.resume()

        let watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        watcher.setEventHandler { [weak self] in
            guard let self, self.childPID == pid, self.reapLocked(pid, options: 0) else { return }
            self.finishLocked()
        }
        processSource = watcher
        watcher.resume()

        if reapLocked(pid, options: WNOHANG) {
            finishLocked()
        }
    }

    // MARK: - 输入 / 调整窗口 / 关闭

    public func write(_ text: String) {
        write(data: Data(text.utf8))
    }

    public func write(data: Data) {
        guard !data.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, self.runningFlag, !self.finishedFlag else { return }
            self.pending.append(data)
            if self.writeSource == nil { self.flushLocked() }
        }
    }

    public func resize(cols: UInt16, rows: UInt16) {
        queue.async { [weak self] in
            guard let self, self.runningFlag, let master = self.master, cols > 0, rows > 0 else { return }
            var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(master.fd, TIOCSWINSZ, &ws)
        }
    }

    /// 异步关闭：向 ssh 发送 SIGTERM（必要时 SIGKILL）并清理临时 known_hosts；不在调用线程等待。
    public func close() {
        queue.async { [weak self] in
            guard let self else { return }
            self.terminateLocked()
        }
    }

    private func terminateLocked() {
        guard startedFlag, !finishedFlag else { return }
        if let pid = childPID {
            kill(pid, SIGTERM)
            var reaped = false
            for _ in 0..<20 {
                if reapLocked(pid, options: WNOHANG) { reaped = true; break }
                usleep(5_000)
            }
            if !reaped, childPID == pid {
                kill(pid, SIGKILL)
                _ = reapLocked(pid, options: 0)
            }
        }
        finishLocked()
    }

    // MARK: - 读写与进程收尾

    private func flushLocked() {
        guard let master else { pending.removeAll(); return }
        while !pending.isEmpty {
            let written = pending.withUnsafeBytes { Darwin.write(master.fd, $0.baseAddress, $0.count) }
            if written < 0 && errno == EINTR { continue }
            if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                guard writeSource == nil else { return }
                let writer = DispatchSource.makeWriteSource(fileDescriptor: master.fd, queue: queue)
                writer.setEventHandler { [weak self] in
                    guard let self, self.master === master else { return }
                    self.flushLocked()
                }
                writer.setCancelHandler { withExtendedLifetime(master) {} }
                writeSource = writer
                writer.resume()
                return
            }
            guard written > 0 else { pending.removeAll(); break }
            pending.removeFirst(written)
        }
        writeSource?.cancel()
        writeSource = nil
    }

    private func readMasterLocked(_ box: FDBox, limit: Int) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var remaining = limit
        while remaining > 0 {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(box.fd, base, min(raw.count, remaining))
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
            guard count > 0 else {
                readSource?.cancel()
                readSource = nil
                return
            }
            deliverOutputLocked(Data(buffer.prefix(count)))
            remaining -= count
        }
    }

    private func readStderrLocked(_ box: FDBox, limit: Int) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        var remaining = limit
        while remaining > 0 {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(box.fd, base, min(raw.count, remaining))
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
            guard count > 0 else {
                stderrSource?.cancel()
                stderrSource = nil
                return
            }
            let data = Data(buffer.prefix(count))
            consumeStderrLocked(data)
            remaining -= count
        }
    }

    /// ssh -v 的 debug 行只用于识别认证成功标记，不进入终端输出与错误诊断；其余 stderr 按行缓冲处理。
    private func consumeStderrLocked(_ data: Data) {
        stderrLineBuffer.append(contentsOf: data)
        while let newline = stderrLineBuffer.firstIndex(of: 0x0A) {
            let line = Array(stderrLineBuffer[..<newline])
            stderrLineBuffer.removeFirst(newline + 1)
            processStderrLineLocked(line, hadNewline: true)
        }
        // 防止异常超长无换行输出无限占用内存：超过上限时按原始行刷新。
        if stderrLineBuffer.count > 65_536 {
            let line = stderrLineBuffer
            stderrLineBuffer.removeAll(keepingCapacity: true)
            processStderrLineLocked(line, hadNewline: false)
        }
    }

    private func flushStderrLineBufferLocked() {
        guard !stderrLineBuffer.isEmpty else { return }
        let line = stderrLineBuffer
        stderrLineBuffer.removeAll()
        processStderrLineLocked(line, hadNewline: false)
    }

    private func processStderrLineLocked(_ rawLine: [UInt8], hadNewline: Bool) {
        var line = String(decoding: rawLine, as: UTF8.self)
        while line.hasSuffix("\r") { line.removeLast() }
        if line.hasPrefix("Authenticated to ") {
            authenticatedFlag = true
            return
        }
        if line.hasPrefix("debug1: ") || line.hasPrefix("debug2: ") || line.hasPrefix("debug3: ")
            || line.hasPrefix("OpenSSH_") || line.hasPrefix("Transferred: ") || line.hasPrefix("Bytes per second: ") {
            return
        }
        guard !line.isEmpty else { return }
        let rendered = hadNewline ? line + "\n" : line
        let data = Data(rendered.utf8)
        diagnostics.append(data)
        if diagnostics.count > 32_768 {
            diagnostics.removeFirst(diagnostics.count - 32_768)
        }
        deliverStderrLocked(data)
    }

    private func deliverOutputLocked(_ data: Data) {
        guard !data.isEmpty else { return }
        // 兜底：远端 PTY 只可能在认证通过后产生输出；即使某版本 ssh 未输出 "Authenticated to ..." 也能确认连接阶段成功。
        authenticatedFlag = true
        guard let handler = outputHandler else { return }
        DispatchQueue.main.async { handler(data) }
    }

    private func deliverStderrLocked(_ data: Data) {
        guard !data.isEmpty, let handler = outputHandler else { return }
        var converted = Data()
        converted.reserveCapacity(data.count + 8)
        for byte in data {
            if byte == 0x0A && !lastStderrByteWasCR {
                converted.append(0x0D)
            }
            converted.append(byte)
            lastStderrByteWasCR = (byte == 0x0D)
        }
        DispatchQueue.main.async { handler(converted) }
    }

    @discardableResult
    private func reapLocked(_ pid: pid_t, options: Int32) -> Bool {
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(pid, &status, options)
        } while result < 0 && errno == EINTR
        if result == 0 { return false }
        if result == pid {
            childPID = nil
            let signal = status & 0x7f
            if signal == 0 {
                exitStatusValue = Int32((status >> 8) & 0xff)
            } else {
                exitStatusValue = nil
            }
            return true
        }
        if result < 0 && errno == ECHILD {
            childPID = nil
            return true
        }
        return false
    }

    private func finishLocked() {
        guard !finishedFlag else { return }
        finishedFlag = true
        if let box = master { readMasterLocked(box, limit: 65536) }
        if let box = stderrBox { readStderrLocked(box, limit: 65536) }
        flushStderrLineBufferLocked()
        processSource?.cancel()
        processSource = nil
        readSource?.cancel()
        readSource = nil
        stderrSource?.cancel()
        stderrSource = nil
        writeSource?.cancel()
        writeSource = nil
        pending.removeAll()
        master = nil
        stderrBox = nil
        removeTempKnownHostsLocked()
        askpassCleanup?()
        askpassCleanup = nil
        runningFlag = false
        let diag = String(decoding: diagnostics, as: UTF8.self)
        diagnostics.removeAll()
        exitErrorValue = SystemSSHSupport.mapSSHExit(exitStatus: exitStatusValue, diagnostics: diag)
        if let handler = exitHandler {
            let status = exitStatusValue
            DispatchQueue.main.async { handler(status) }
        }
    }

    private func removeTempKnownHostsLocked() {
        if let url = tempKnownHostsURL {
            tempKnownHostsURL = nil
            SystemSSHSupport.removeTemporaryKnownHosts(url)
        }
        if let url = tempConfigURL {
            tempConfigURL = nil
            SSHConfigWhitelist.removeTemporaryConfig(url)
        }
    }
}
