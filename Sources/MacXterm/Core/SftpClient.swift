import Foundation
import NIOCore
import NIOSSH

/// SFTP 文件条目（远端或本地）。
public struct SftpEntry: Equatable, Hashable, Identifiable {
    public var path: String
    public var name: String
    public var isDirectory: Bool
    public var size: Int64
    public var modified: Date?

    public var id: String { path }

    public init(path: String, name: String, isDirectory: Bool, size: Int64 = 0, modified: Date? = nil) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
    }
}

/// SFTP 错误。
public enum SftpError: Error, LocalizedError {
    case notConnected
    case authFailed
    case keyFailed(String)
    case timeout(String)
    case protocolError(String)
    case ioError(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "未连接"
        case .authFailed: return "认证失败"
        case .keyFailed(let s): return "私钥错误: \(s)"
        case .timeout(let s): return "超时: \(s)"
        case .protocolError(let s): return "协议错误: \(s)"
        case .ioError(let s): return "I/O 错误: \(s)"
        case .cancelled: return "已取消"
        }
    }
}

/// SFTP 连接参数。
public struct SftpConfig {
    public var host: String
    public var port: UInt16
    public var user: String
    public var password: String?
    public var privateKeyPath: String?
    /// 加密 OpenSSH 私钥的口令；明文只短暂驻留内存，不落盘或日志。
    public var privateKeyPassphrase: String?
    public var connectTimeout: TimeInterval = 30
    public var idleTimeout: TimeInterval = 60
    /// 连接或请求超时后的重试次数（0 表示不重试）。
    public var retryCount: Int = 1

    public init(host: String, port: UInt16 = 22, user: String,
                password: String? = nil, privateKeyPath: String? = nil,
                privateKeyPassphrase: String? = nil,
                connectTimeout: TimeInterval = 30,
                idleTimeout: TimeInterval = 60,
                retryCount: Int = 1) {
        self.host = host
        self.port = port
        self.user = user
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.privateKeyPassphrase = privateKeyPassphrase
        self.connectTimeout = connectTimeout
        self.idleTimeout = idleTimeout
        self.retryCount = retryCount
    }
}

/// SFTP 客户端协议。
/// 传输层实现可替换（例如基于 libssh2 的 SSH 子系统实现）。
public protocol SftpClientProtocol: AnyObject {
    var config: SftpConfig { get }
    var isConnected: Bool { get }
    func connect() async throws
    func disconnect()
    func cancel()
    func listDirectory(_ path: String) async throws -> [SftpEntry]
    func download(remote: String, local: URL, progress: ((Int64, Int64) -> Void)?) async throws
    func upload(local: URL, remote: String, progress: ((Int64, Int64) -> Void)?) async throws
    func createDirectory(_ path: String) async throws
    func remove(_ path: String) async throws
    func rename(from: String, to: String) async throws
}

public extension SftpClientProtocol {
    func cancel() {}
    func resetCancellation() {}
}

/// 本地文件系统实现：用于 SFTP 面板的本地侧浏览，也便于无 SSH 环境下测试 UI。
public final class LocalSftpClient: SftpClientProtocol {
    public let config: SftpConfig
    public private(set) var isConnected = false

    public init(root: String = NSHomeDirectory()) {
        self.config = SftpConfig(host: "localhost", port: 0, user: "local")
    }

    public func connect() async throws { isConnected = true }
    public func disconnect() { isConnected = false }

    public func listDirectory(_ path: String) async throws -> [SftpEntry] {
        let url = URL(fileURLWithPath: path.isEmpty ? NSHomeDirectory() : path)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let items = try FileManager.default.contentsOfDirectory(at: url,
                                                                includingPropertiesForKeys: keys,
                                                                options: [.skipsHiddenFiles])
        return items.compactMap { item in
            guard let values = try? item.resourceValues(forKeys: Set(keys)) else { return nil }
            return SftpEntry(path: item.path,
                             name: item.lastPathComponent,
                             isDirectory: values.isDirectory ?? false,
                             size: Int64(values.fileSize ?? 0),
                             modified: values.contentModificationDate)
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    public func download(remote: String, local: URL, progress: ((Int64, Int64) -> Void)?) async throws {
        let src = URL(fileURLWithPath: remote)
        let data = try Data(contentsOf: src)
        try data.write(to: local)
        progress?(Int64(data.count), Int64(data.count))
    }

    public func upload(local: URL, remote: String, progress: ((Int64, Int64) -> Void)?) async throws {
        let data = try Data(contentsOf: local)
        try data.write(to: URL(fileURLWithPath: remote))
        progress?(Int64(data.count), Int64(data.count))
    }

    public func createDirectory(_ path: String) async throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    public func remove(_ path: String) async throws {
        try FileManager.default.removeItem(atPath: path)
    }

    public func rename(from: String, to: String) async throws {
        try FileManager.default.moveItem(atPath: from, toPath: to)
    }
}

/// 远程 SFTP 客户端：在 P1 的 SSH 连接上打开 `sftp` 子系统，实现 SFTP v3 协议。
///
/// 两种用法：
/// - `RemoteSftpClient(connection:)`：复用已认证的 `SSHConnection`；
/// - `RemoteSftpClient(config:)`：自己按 `SftpConfig` 建立 SSH 连接（密码或 OpenSSH 私钥）。
public final class RemoteSftpClient: SftpClientProtocol {
    public let config: SftpConfig
    public private(set) var isConnected = false

    /// 主机密钥策略；默认 `.acceptAny` 便于本地使用，生产请显式 pin 或改 `.custom`。
    public var hostKeyPolicy: HostKeyPolicy = .acceptAny
    public var connectTimeout: TimeInterval
    public var idleTimeout: TimeInterval
    public var retryCount: Int

    private var sshConnection: SSHConnection?
    private var ownedConnection: SSHConnection?
    private var childChannel: Channel?
    private var handler: SFTPClientHandler?
    private var eventLoop: EventLoop?
    private var nextRequestID: UInt32 = 1
    private let stateQueue = DispatchQueue(label: "macxterm.sftp.state")
    private let stateLock = NSLock()
    private var operationEpoch: UInt64 = 1
    private var cancelledEpoch: UInt64 = 0
    private var cancelRequested = false
    private var activeWait: WaitCancellable?

    /// 分块大小（SFTP v3 常用 32KB，避免超出服务端包上限）。
    public var chunkSize: Int = 32 * 1024

    public init(config: SftpConfig) {
        self.config = config
        self.connectTimeout = config.connectTimeout
        self.idleTimeout = config.idleTimeout
        self.retryCount = config.retryCount
    }

    /// 复用已经建立并认证完成的 SSH 连接。
    public init(connection: SSHConnection) {
        self.sshConnection = connection
        self.config = SftpConfig(host: connection.config.host, port: connection.config.port,
                                 user: connection.config.user)
        self.connectTimeout = 30
        self.idleTimeout = 60
        self.retryCount = 1
    }

    /// 取消当前进行中的连接或传输，使等待中的 SFTP 请求立即以 `.cancelled` 结束。
    /// 标志会持续到下一次顶层操作调用 `resetCancellation()`，确保递归传输的每一步都能感知取消。
    public func cancel() {
        let waiter: WaitCancellable?
        stateLock.lock()
        cancelRequested = true
        cancelledEpoch = operationEpoch
        waiter = activeWait
        activeWait = nil
        stateLock.unlock()
        waiter?.cancel()
    }

    public func resetCancellation() {
        stateLock.lock()
        cancelRequested = false
        cancelledEpoch = 0
        stateLock.unlock()
    }

    public func connect() async throws {
        if isConnected { return }
        resetCancellation()
        beginOperation()
        let transport: SSHConnection
        if let sshConnection {
            transport = sshConnection
        } else {
            guard !config.host.isEmpty, !config.user.isEmpty else {
                throw SftpError.authFailed
            }
            let method = try makeAuthMethod()
            let sshConfig = SSHConfig(host: config.host,
                                      port: config.port == 0 ? 22 : config.port,
                                      user: config.user,
                                      authMethod: method,
                                      timeout: connectTimeout)
            var connected: SSHConnection?
            var lastError: Error?
            for attempt in 0...max(0, retryCount) {
                try checkCancelled()
                let connection = try SSHConnection(config: sshConfig)
                do {
                    try await connectAttempt(connection)
                    connected = connection
                    lastError = nil
                    break
                } catch {
                    lastError = error
                    if attempt >= retryCount || !isRetryable(error) { break }
                    try await backoff(attempt: attempt + 1)
                }
            }
            guard let connection = connected else {
                throw lastError ?? SftpError.authFailed
            }
            ownedConnection = connection
            transport = connection
        }
        guard transport.isHandshakeComplete, transport.isActive else { throw SftpError.notConnected }

        let channel: Channel
        do {
            channel = try await runWithDeadline(seconds: connectTimeout,
                                                message: "创建 SSH 会话通道超时") {
                try transport.makeSessionChannel()
            }
            // 超时/取消后迟到的通道不能继续持有；这里统一回收自建连接。
            try checkCancelled()
        } catch {
            if let owned = ownedConnection {
                owned.close()
                ownedConnection = nil
            }
            throw error
        }
        let handler = SFTPClientHandler()
        let sandbox = SFTPChannel(eventLoop: channel.eventLoop, channel: channel, handler: handler)
        do {
            try await openSubsystem(channel: channel, handler: handler)
            try await requestVersion(sandbox: sandbox)
        } catch {
            try? await closeChannel(channel)
            if let owned = ownedConnection {
                owned.close()
                ownedConnection = nil
            }
            throw error
        }
        self.childChannel = channel
        self.handler = handler
        self.eventLoop = channel.eventLoop
        self.sandbox = sandbox
        stateQueue.sync { isConnected = true }
    }

    public func disconnect() {
        cancel()
        stateQueue.sync { isConnected = false }
        if let channel = childChannel {
            let loop = channel.eventLoop
            loop.execute { channel.close(promise: nil) }
        }
        childChannel = nil
        handler = nil
        ownedConnection?.close()
        ownedConnection = nil
    }

    // MARK: - 文件操作

    public func listDirectory(_ path: String) async throws -> [SftpEntry] {
        beginOperation()
        let sandbox = try requireSandbox()
        let directory = path.isEmpty ? "." : path
        let handle = try await openHandle(opendir: directory, sandbox: sandbox)
        do {
            var entries: [SftpEntry] = []
            while true {
                try checkCancelled()
                let response = try await send({ SFTPWire.encodeReadDir(id: $0, handle: handle) }, sandbox: sandbox)
                switch response {
                case .name(_, let batch):
                    for item in batch where item.filename != "." && item.filename != ".." {
                        let attrs = item.attributes
                        entries.append(SftpEntry(
                            path: joinPath(directory, item.filename),
                            name: item.filename,
                            isDirectory: attrs.isDirectory,
                            size: Int64(truncatingIfNeeded: attrs.size),
                            modified: attrs.modified
                        ))
                    }
                case .status(_, let code, _) where code == .eof:
                    closeHandleBestEffort(handle, sandbox: sandbox)
                    return entries
                case .status(_, let code, let message):
                    closeHandleBestEffort(handle, sandbox: sandbox)
                    throw SftpError.protocolError(message.isEmpty ? "READDIR 失败: \(code.desc)" : message)
                default:
                    closeHandleBestEffort(handle, sandbox: sandbox)
                    throw SftpError.protocolError("READDIR 响应类型无效")
                }
            }
        } catch {
            closeHandleBestEffort(handle, sandbox: sandbox)
            throw error
        }
    }

    public func download(remote: String, local: URL, progress: ((Int64, Int64) -> Void)?) async throws {
        beginOperation()
        let sandbox = try requireSandbox()
        let total = (try? await statSize(remote, sandbox: sandbox)) ?? 0
        let handle = try await openHandle(open: remote, flags: [.read], sandbox: sandbox)
        var received: Int64 = 0
        do {
            FileManager.default.createFile(atPath: local.path, contents: nil)
            guard let file = FileHandle(forWritingAtPath: local.path) else {
                throw SftpError.ioError("无法写入本地文件: \(local.path)")
            }
            defer { try? file.close() }
            while true {
                try checkCancelled()
                let response = try await send(
                    { SFTPWire.encodeRead(id: $0, handle: handle, offset: UInt64(received), length: UInt32(chunkSize)) },
                    sandbox: sandbox, retryOnTimeout: true)
                switch response {
                case .data(_, let chunk):
                    if chunk.isEmpty {
                        // 某些服务端用空 DATA 表示读完；保守按 EOF 处理避免死循环。
                        progress?(received, max(total, received))
                        closeHandleBestEffort(handle, sandbox: sandbox)
                        return
                    }
                    try file.write(contentsOf: chunk)
                    received += Int64(chunk.count)
                    progress?(received, max(total, received))
                case .status(_, .eof, _):
                    closeHandleBestEffort(handle, sandbox: sandbox)
                    progress?(received, max(total, received))
                    return
                case .status(_, let code, let message):
                    closeHandleBestEffort(handle, sandbox: sandbox)
                    throw SftpError.protocolError(message.isEmpty ? "READ 失败: \(code.desc)" : message)
                default:
                    closeHandleBestEffort(handle, sandbox: sandbox)
                    throw SftpError.protocolError("READ 响应类型无效")
                }
            }
        } catch {
            closeHandleBestEffort(handle, sandbox: sandbox)
            throw error
        }
    }

    public func upload(local: URL, remote: String, progress: ((Int64, Int64) -> Void)?) async throws {
        beginOperation()
        let sandbox = try requireSandbox()
        guard let data = FileManager.default.contents(atPath: local.path) else {
            throw SftpError.ioError("无法读取本地文件: \(local.path)")
        }
        let total = Int64(data.count)
        let handle = try await openHandle(open: remote, flags: [.write, .creat, .trunc], sandbox: sandbox)
        var sent: Int64 = 0
        do {
            while sent < total {
                try checkCancelled()
                let end = min(sent + Int64(chunkSize), total)
                let chunk = data.subdata(in: Int(sent)..<Int(end))
                let response = try await send(
                    { SFTPWire.encodeWrite(id: $0, handle: handle, offset: UInt64(sent), data: chunk) },
                    sandbox: sandbox, retryOnTimeout: true)
                switch response {
                case .status(_, .ok, _):
                    sent += Int64(chunk.count)
                    progress?(sent, total)
                case .status(_, let code, let message):
                    throw SftpError.protocolError(message.isEmpty ? "WRITE 失败: \(code.desc)" : message)
                default:
                    throw SftpError.protocolError("WRITE 响应类型无效")
                }
            }
            try await closeHandle(handle, sandbox: sandbox)
        } catch {
            closeHandleBestEffort(handle, sandbox: sandbox)
            throw error
        }
        if total == 0 { progress?(0, 0) }
    }

    public func createDirectory(_ path: String) async throws {
        beginOperation()
        let sandbox = try requireSandbox()
        let response = try await send({ SFTPWire.encodeMkDir(id: $0, path: path) }, sandbox: sandbox)
        try expectOK(response, operation: "MKDIR")
    }

    public func remove(_ path: String) async throws {
        beginOperation()
        let sandbox = try requireSandbox()
        // 目录需要 RMDIR，文件用 REMOVE；先探测类型。
        var isDirectory = false
        if let attrs = try? await lstat(path, sandbox: sandbox) {
            isDirectory = attrs.isDirectory
        }
        let response = try await send({ id in
            isDirectory ? SFTPWire.encodeRmDir(id: id, path: path) : SFTPWire.encodeRemove(id: id, path: path)
        }, sandbox: sandbox)
        try expectOK(response, operation: isDirectory ? "RMDIR" : "REMOVE")
    }

    public func rename(from: String, to: String) async throws {
        beginOperation()
        let sandbox = try requireSandbox()
        let response = try await send({ SFTPWire.encodeRename(id: $0, from: from, to: to) }, sandbox: sandbox)
        try expectOK(response, operation: "RENAME")
    }

    // MARK: - 协议内部

    private struct SFTPChannel {
        let eventLoop: EventLoop
        let channel: Channel
        let handler: SFTPClientHandler
    }

    private var sandbox: SFTPChannel?

    private func requireSandbox() throws -> SFTPChannel {
        guard let sandbox, isConnected else { throw SftpError.notConnected }
        return sandbox
    }

    private func nextID() -> UInt32 {
        stateQueue.sync {
            defer { nextRequestID &+= 1 }
            if nextRequestID == 0 { nextRequestID = 1 }
            return nextRequestID
        }
    }

    private func beginOperation() {
        stateLock.lock()
        operationEpoch &+= 1
        stateLock.unlock()
    }

    private func checkCancelled() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        if cancelRequested || cancelledEpoch >= operationEpoch { throw SftpError.cancelled }
    }

    private func isCancelledNow() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelRequested || cancelledEpoch >= operationEpoch
    }

    private func setActiveWait(_ waiter: WaitCancellable?) {
        stateLock.lock()
        activeWait = waiter
        stateLock.unlock()
    }

    private func clearActiveWait(_ box: WaitCancellable) {
        stateLock.lock()
        if activeWait === box { activeWait = nil }
        stateLock.unlock()
    }

    private func isRetryable(_ error: Error) -> Bool {
        if let sftpError = error as? SftpError {
            if case .timeout = sftpError { return true }
            return false
        }
        if let sshError = error as? SSHError {
            return sshError == .timeout
        }
        return false
    }

    private func backoff(attempt: Int) async throws {
        do {
            try await Task.sleep(nanoseconds: 150_000_000 * UInt64(attempt))
        } catch {
            throw SftpError.cancelled
        }
    }

    /// SSHConnection.connect 是阻塞调用：超时或取消时先让等待方返回，
    /// 阻塞调用结束后再由它自己关闭迟到的连接，避免跨线程并发 close。
    private func connectAttempt(_ connection: SSHConnection) async throws {
        let box = PendingWait<Void>(timeout: connectTimeout,
                                    timeoutMessage: "连接 SSH 服务器超过 \(Int(connectTimeout)) 秒")
        setActiveWait(box)
        box.onFinish = { [weak self] in self?.clearActiveWait(box) }
        let policy = hostKeyPolicy
        _ = Task.detached {
            do {
                try connection.connect(hostKeyPolicy: policy)
                // finish 返回 false 说明等待方已超时/取消，这条迟到的连接只能由本任务关闭。
                if !box.finish(.success(())) {
                    connection.close()
                }
            } catch {
                box.finish(.failure(error))
            }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.attach(continuation: continuation) { [weak self] in
                    guard let self else { return false }
                    return !self.isCancelledNow()
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    private func runWithDeadline<T>(seconds: TimeInterval,
                                    message: String,
                                    body: @escaping () async throws -> T) async throws -> T {
        try checkCancelled()
        let box = PendingWait<T>(timeout: seconds, timeoutMessage: message)
        setActiveWait(box)
        box.onFinish = { [weak self] in self?.clearActiveWait(box) }
        _ = Task.detached {
            do { box.finish(.success(try await body())) }
            catch { box.finish(.failure(error)) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.attach(continuation: continuation) { [weak self] in
                    guard let self else { return false }
                    return !self.isCancelledNow()
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    private func waitForFuture<T>(_ future: EventLoopFuture<T>,
                                  timeout: TimeInterval,
                                  message: String,
                                  ignoreCancellation: Bool = false) async throws -> T {
        if !ignoreCancellation { try checkCancelled() }
        let box = PendingWait<T>(timeout: timeout, timeoutMessage: message)
        if !ignoreCancellation {
            setActiveWait(box)
            box.onFinish = { [weak self] in self?.clearActiveWait(box) }
        }
        future.whenComplete { result in
            box.finish(result.mapError { error in
                if error is SftpError { return error }
                return SftpError.ioError("\(error)")
            })
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.attach(continuation: continuation) { [weak self] in
                    guard !ignoreCancellation else { return true }
                    guard let self else { return false }
                    return !self.isCancelledNow()
                }
            }
        } onCancel: {
            if !ignoreCancellation { box.cancel() }
        }
    }

    private func send(_ makeFrame: (UInt32) -> Data,
                      sandbox: SFTPChannel,
                      retryOnTimeout: Bool = false,
                      ignoreCancellation: Bool = false,
                      timeout: TimeInterval? = nil) async throws -> SFTPResponse {
        var attempt = 0
        while true {
            if !ignoreCancellation { try checkCancelled() }
            let id = nextID()
            let future = sandbox.handler.request(id: id, frame: makeFrame(id),
                                                 eventLoop: sandbox.eventLoop, channel: sandbox.channel)
            let limit = timeout ?? idleTimeout
            do {
                return try await waitForFuture(future, timeout: limit,
                                               message: "SFTP 请求超过 \(Int(limit)) 秒无响应",
                                               ignoreCancellation: ignoreCancellation)
            } catch {
                guard retryOnTimeout, attempt < retryCount, isRetryable(error) else { throw error }
                attempt += 1
                try await backoff(attempt: attempt)
            }
        }
    }

    private func makeAuthMethod() throws -> SSHAuthMethod {
        if let keyPath = config.privateKeyPath, !keyPath.isEmpty {
            // SSHConnection.makeUserAuthDelegate 按该 authMethod 调 OpenSSHKey.parse(path:passphrase:) 解析并签名；
            // 此处先解析一次，尽早给出私钥/口令的明确中文错误。
            do {
                _ = try OpenSSHKey.parse(path: keyPath, passphrase: config.privateKeyPassphrase)
            } catch {
                throw SftpError.keyFailed(error.localizedDescription)
            }
            return .privateKey(path: keyPath, passphrase: config.privateKeyPassphrase)
        }
        if let password = config.password, !password.isEmpty {
            return .password(password)
        }
        return .custom
    }

    private func openSubsystem(channel: Channel, handler: SFTPClientHandler) async throws {
        let acceptance = channel.eventLoop.makePromise(of: Void.self)
        handler.subsystemAcceptance = acceptance
        _ = try await waitForFuture(channel.eventLoop.flatSubmit {
            channel.pipeline.addHandler(handler)
        }, timeout: connectTimeout, message: "添加 sftp 子系统处理器超时")
        _ = try await waitForFuture(channel.eventLoop.flatSubmit {
            channel.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true))
        }, timeout: connectTimeout, message: "打开 sftp 子系统超时")
        try await waitForFuture(acceptance.futureResult, timeout: connectTimeout,
                                message: "等待 sftp 子系统确认超时")
    }

    private func requestVersion(sandbox: SFTPChannel) async throws {
        let versionFuture = sandbox.handler.waitVersion(eventLoop: sandbox.eventLoop)
        sandbox.handler.send(SFTPWire.encodeInit(), eventLoop: sandbox.eventLoop, channel: sandbox.channel)
        try await waitForFuture(versionFuture, timeout: connectTimeout, message: "等待 SFTP 版本协商超时")
    }

    private func closeChannel(_ channel: Channel) async throws {
        try? await channel.eventLoop.submit { channel.close(promise: nil) }.get()
    }

    private func openHandle(opendir path: String, sandbox: SFTPChannel) async throws -> Data {
        let response = try await send({ SFTPWire.encodeOpenDir(id: $0, path: path) }, sandbox: sandbox)
        switch response {
        case .handle(_, let handle): return handle
        case .status(_, let code, let message):
            throw SftpError.protocolError(message.isEmpty ? "OPENDIR 失败: \(code.desc)" : message)
        default:
            throw SftpError.protocolError("OPENDIR 响应类型无效")
        }
    }

    private func openHandle(open path: String, flags: SFTPOpenFlags, sandbox: SFTPChannel) async throws -> Data {
        let response = try await send({ SFTPWire.encodeOpen(id: $0, path: path, flags: flags) }, sandbox: sandbox)
        switch response {
        case .handle(_, let handle): return handle
        case .status(_, let code, let message):
            throw SftpError.protocolError(message.isEmpty ? "OPEN 失败: \(code.desc)" : message)
        default:
            throw SftpError.protocolError("OPEN 响应类型无效")
        }
    }

    private func closeHandle(_ handle: Data, sandbox: SFTPChannel) async throws {
        // 清理用的 CLOSE 不应被取消标志拦住，也不应让已超时的错误再等满一个空闲超时。
        _ = try await send({ SFTPWire.encodeClose(id: $0, handle: handle) },
                           sandbox: sandbox, ignoreCancellation: true,
                           timeout: min(idleTimeout, 10))
    }

    private func closeHandleBestEffort(_ handle: Data, sandbox: SFTPChannel) {
        let id = nextID()
        sandbox.handler.send(SFTPWire.encodeClose(id: id, handle: handle),
                             eventLoop: sandbox.eventLoop, channel: sandbox.channel)
    }

    private func statSize(_ path: String, sandbox: SFTPChannel) async throws -> Int64 {
        let attrs = try await lstat(path, sandbox: sandbox)
        return Int64(truncatingIfNeeded: attrs.size)
    }

    private func lstat(_ path: String, sandbox: SFTPChannel) async throws -> SFTPFileAttributes {
        let response = try await send({ SFTPWire.encodeLStat(id: $0, path: path) }, sandbox: sandbox)
        switch response {
        case .attrs(_, let attributes): return attributes
        case .status(_, let code, let message):
            throw SftpError.protocolError(message.isEmpty ? "LSTAT 失败: \(code.desc)" : message)
        default:
            throw SftpError.protocolError("LSTAT 响应类型无效")
        }
    }

    private func expectOK(_ response: SFTPResponse, operation: String) throws {
        switch response {
        case .status(_, .ok, _): return
        case .status(_, let code, let message):
            throw SftpError.protocolError(message.isEmpty ? "\(operation) 失败: \(code.desc)" : message)
        default:
            throw SftpError.protocolError("\(operation) 响应类型无效")
        }
    }

    private func joinPath(_ directory: String, _ name: String) -> String {
        if directory == "." || directory.isEmpty { return name }
        if directory.hasSuffix("/") { return directory + name }
        return directory + "/" + name
    }
}

private protocol WaitCancellable: AnyObject {
    func cancel()
}

/// 把 NIO future 的等待统一接入取消标志与空闲超时，确保只恢复一次 continuation。
private final class PendingWait<T>: WaitCancellable, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var outcome: Result<T, Error>?
    private var timer: DispatchSourceTimer?
    private let timeout: TimeInterval
    private let timeoutMessage: String
    var onFinish: (() -> Void)?

    init(timeout: TimeInterval, timeoutMessage: String) {
        self.timeout = timeout
        self.timeoutMessage = timeoutMessage
    }

    func attach(continuation: CheckedContinuation<T, Error>, gate: () -> Bool) {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(with: outcome)
            return
        }
        guard gate() else {
            outcome = .failure(SftpError.cancelled)
            let callback = onFinish
            onFinish = nil
            lock.unlock()
            continuation.resume(throwing: SftpError.cancelled)
            callback?()
            return
        }
        self.continuation = continuation
        if timeout > 0 {
            let source = DispatchSource.makeTimerSource(queue: .global())
            source.schedule(deadline: .now() + timeout)
            source.setEventHandler { [weak self] in
                self?.finish(.failure(SftpError.timeout(self?.timeoutMessage ?? "操作超时")))
            }
            source.resume()
            timer = source
        }
        lock.unlock()
    }

    /// 首次落定返回 true；已超时/取消后再到达的结果返回 false。
    @discardableResult
    func finish(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return false
        }
        let pending = continuation
        continuation = nil
        outcome = result
        timer?.cancel()
        timer = nil
        let callback = onFinish
        onFinish = nil
        lock.unlock()
        pending?.resume(with: result)
        callback?()
        return true
    }

    func cancel() {
        finish(.failure(SftpError.cancelled))
    }
}
