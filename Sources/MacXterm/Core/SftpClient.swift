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
    case protocolError(String)
    case ioError(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "未连接"
        case .authFailed: return "认证失败"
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

    public init(host: String, port: UInt16 = 22, user: String,
                password: String? = nil, privateKeyPath: String? = nil) {
        self.host = host
        self.port = port
        self.user = user
        self.password = password
        self.privateKeyPath = privateKeyPath
    }
}

/// SFTP 客户端协议。
/// 传输层实现可替换（例如基于 libssh2 的 SSH 子系统实现）。
public protocol SftpClientProtocol: AnyObject {
    var config: SftpConfig { get }
    var isConnected: Bool { get }
    func connect() async throws
    func disconnect()
    func listDirectory(_ path: String) async throws -> [SftpEntry]
    func download(remote: String, local: URL, progress: ((Int64, Int64) -> Void)?) async throws
    func upload(local: URL, remote: String, progress: ((Int64, Int64) -> Void)?) async throws
    func createDirectory(_ path: String) async throws
    func remove(_ path: String) async throws
    func rename(from: String, to: String) async throws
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
/// - `RemoteSftpClient(config:)`：自己按 `SftpConfig` 建立 SSH 连接（密码或未加密 OpenSSH 私钥）。
public final class RemoteSftpClient: SftpClientProtocol {
    public let config: SftpConfig
    public private(set) var isConnected = false

    /// 主机密钥策略；默认 `.acceptAny` 便于本地使用，生产请显式 pin 或改 `.custom`。
    public var hostKeyPolicy: HostKeyPolicy = .acceptAny

    private var sshConnection: SSHConnection?
    private var ownedConnection: SSHConnection?
    private var childChannel: Channel?
    private var handler: SFTPClientHandler?
    private var eventLoop: EventLoop?
    private var nextRequestID: UInt32 = 1
    private let stateQueue = DispatchQueue(label: "macxterm.sftp.state")

    /// 分块大小（SFTP v3 常用 32KB，避免超出服务端包上限）。
    public var chunkSize: Int = 32 * 1024

    public init(config: SftpConfig) {
        self.config = config
    }

    /// 复用已经建立并认证完成的 SSH 连接。
    public init(connection: SSHConnection) {
        self.sshConnection = connection
        self.config = SftpConfig(host: connection.config.host, port: connection.config.port,
                                 user: connection.config.user)
    }

    public func connect() async throws {
        if isConnected { return }
        let transport: SSHConnection
        if let sshConnection {
            transport = sshConnection
        } else {
            guard !config.host.isEmpty, !config.user.isEmpty else { throw SftpError.authFailed }
            let method = makeAuthMethod()
            let sshConfig = SSHConfig(host: config.host,
                                      port: config.port == 0 ? 22 : config.port,
                                      user: config.user,
                                      authMethod: method)
            let connection = try SSHConnection(config: sshConfig)
            try connection.connect(hostKeyPolicy: hostKeyPolicy)
            ownedConnection = connection
            transport = connection
        }
        guard transport.isHandshakeComplete, transport.isActive else { throw SftpError.notConnected }

        let channel = try transport.makeSessionChannel()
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
        let sandbox = try requireSandbox()
        let directory = path.isEmpty ? "." : path
        let handle = try await openHandle(opendir: directory, sandbox: sandbox)
        do {
            var entries: [SftpEntry] = []
            while true {
                let id = nextID()
                let response = try await send(SFTPWire.encodeReadDir(id: id, handle: handle), id: id, sandbox: sandbox)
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
                    try? await closeHandle(handle, sandbox: sandbox)
                    return entries
                case .status(_, let code, let message):
                    try? await closeHandle(handle, sandbox: sandbox)
                    throw SftpError.protocolError(message.isEmpty ? "READDIR 失败: \(code.desc)" : message)
                default:
                    try? await closeHandle(handle, sandbox: sandbox)
                    throw SftpError.protocolError("READDIR 响应类型无效")
                }
            }
        } catch {
            try? await closeHandle(handle, sandbox: sandbox)
            throw error
        }
    }

    public func download(remote: String, local: URL, progress: ((Int64, Int64) -> Void)?) async throws {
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
                let id = nextID()
                let response = try await send(
                    SFTPWire.encodeRead(id: id, handle: handle, offset: UInt64(received), length: UInt32(chunkSize)),
                    id: id, sandbox: sandbox)
                switch response {
                case .data(_, let chunk):
                    if chunk.isEmpty {
                        // 某些服务端用空 DATA 表示读完；保守按 EOF 处理避免死循环。
                        progress?(received, max(total, received))
                        try? await closeHandle(handle, sandbox: sandbox)
                        return
                    }
                    try file.write(contentsOf: chunk)
                    received += Int64(chunk.count)
                    progress?(received, max(total, received))
                case .status(_, .eof, _):
                    try? await closeHandle(handle, sandbox: sandbox)
                    progress?(received, max(total, received))
                    return
                case .status(_, let code, let message):
                    try? await closeHandle(handle, sandbox: sandbox)
                    throw SftpError.protocolError(message.isEmpty ? "READ 失败: \(code.desc)" : message)
                default:
                    try? await closeHandle(handle, sandbox: sandbox)
                    throw SftpError.protocolError("READ 响应类型无效")
                }
            }
        } catch {
            try? await closeHandle(handle, sandbox: sandbox)
            throw error
        }
    }

    public func upload(local: URL, remote: String, progress: ((Int64, Int64) -> Void)?) async throws {
        let sandbox = try requireSandbox()
        guard let data = FileManager.default.contents(atPath: local.path) else {
            throw SftpError.ioError("无法读取本地文件: \(local.path)")
        }
        let total = Int64(data.count)
        let handle = try await openHandle(open: remote, flags: [.write, .creat, .trunc], sandbox: sandbox)
        var sent: Int64 = 0
        do {
            while sent < total {
                let end = min(sent + Int64(chunkSize), total)
                let chunk = data.subdata(in: Int(sent)..<Int(end))
                let id = nextID()
                let response = try await send(
                    SFTPWire.encodeWrite(id: id, handle: handle, offset: UInt64(sent), data: chunk),
                    id: id, sandbox: sandbox)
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
            try? await closeHandle(handle, sandbox: sandbox)
            throw error
        }
        if total == 0 { progress?(0, 0) }
    }

    public func createDirectory(_ path: String) async throws {
        let sandbox = try requireSandbox()
        let id = nextID()
        let response = try await send(SFTPWire.encodeMkDir(id: id, path: path), id: id, sandbox: sandbox)
        try expectOK(response, operation: "MKDIR")
    }

    public func remove(_ path: String) async throws {
        let sandbox = try requireSandbox()
        // 目录需要 RMDIR，文件用 REMOVE；先探测类型。
        var isDirectory = false
        if let attrs = try? await lstat(path, sandbox: sandbox) {
            isDirectory = attrs.isDirectory
        }
        let id = nextID()
        let frame = isDirectory
            ? SFTPWire.encodeRmDir(id: id, path: path)
            : SFTPWire.encodeRemove(id: id, path: path)
        let response = try await send(frame, id: id, sandbox: sandbox)
        try expectOK(response, operation: isDirectory ? "RMDIR" : "REMOVE")
    }

    public func rename(from: String, to: String) async throws {
        let sandbox = try requireSandbox()
        let id = nextID()
        let response = try await send(SFTPWire.encodeRename(id: id, from: from, to: to), id: id, sandbox: sandbox)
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

    private func send(_ frame: Data, id: UInt32, sandbox: SFTPChannel) async throws -> SFTPResponse {
        let future = sandbox.handler.request(id: id, frame: frame, eventLoop: sandbox.eventLoop, channel: sandbox.channel)
        do {
            return try await future.get()
        } catch let error as SftpError {
            throw error
        } catch {
            throw SftpError.ioError("\(error)")
        }
    }

    private func makeAuthMethod() -> SSHAuthMethod {
        if let keyPath = config.privateKeyPath {
            return .privateKey(path: keyPath, passphrase: nil)
        }
        if let password = config.password {
            return .password(password)
        }
        return .custom
    }

    private func openSubsystem(channel: Channel, handler: SFTPClientHandler) async throws {
        let acceptance = channel.eventLoop.makePromise(of: Void.self)
        handler.subsystemAcceptance = acceptance
        try await channel.eventLoop.flatSubmit {
            channel.pipeline.addHandler(handler)
        }.get()
        try await channel.eventLoop.flatSubmit {
            channel.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true))
        }.get()
        try await acceptance.futureResult.get()
    }

    private func requestVersion(sandbox: SFTPChannel) async throws {
        let versionFuture = sandbox.handler.waitVersion(eventLoop: sandbox.eventLoop)
        sandbox.handler.send(SFTPWire.encodeInit(), eventLoop: sandbox.eventLoop, channel: sandbox.channel)
        try await versionFuture.get()
    }

    private func closeChannel(_ channel: Channel) async throws {
        try? await channel.eventLoop.submit { channel.close(promise: nil) }.get()
    }

    private func openHandle(opendir path: String, sandbox: SFTPChannel) async throws -> Data {
        let id = nextID()
        let response = try await send(SFTPWire.encodeOpenDir(id: id, path: path), id: id, sandbox: sandbox)
        switch response {
        case .handle(_, let handle): return handle
        case .status(_, let code, let message):
            throw SftpError.protocolError(message.isEmpty ? "OPENDIR 失败: \(code.desc)" : message)
        default:
            throw SftpError.protocolError("OPENDIR 响应类型无效")
        }
    }

    private func openHandle(open path: String, flags: SFTPOpenFlags, sandbox: SFTPChannel) async throws -> Data {
        let id = nextID()
        let response = try await send(SFTPWire.encodeOpen(id: id, path: path, flags: flags), id: id, sandbox: sandbox)
        switch response {
        case .handle(_, let handle): return handle
        case .status(_, let code, let message):
            throw SftpError.protocolError(message.isEmpty ? "OPEN 失败: \(code.desc)" : message)
        default:
            throw SftpError.protocolError("OPEN 响应类型无效")
        }
    }

    private func closeHandle(_ handle: Data, sandbox: SFTPChannel) async throws {
        let id = nextID()
        _ = try await send(SFTPWire.encodeClose(id: id, handle: handle), id: id, sandbox: sandbox)
    }

    private func statSize(_ path: String, sandbox: SFTPChannel) async throws -> Int64 {
        let attrs = try await lstat(path, sandbox: sandbox)
        return Int64(truncatingIfNeeded: attrs.size)
    }

    private func lstat(_ path: String, sandbox: SFTPChannel) async throws -> SFTPFileAttributes {
        let id = nextID()
        let response = try await send(SFTPWire.encodeLStat(id: id, path: path), id: id, sandbox: sandbox)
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
