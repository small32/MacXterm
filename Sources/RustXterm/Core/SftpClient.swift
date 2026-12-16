import Foundation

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
    public private(set) var isConnected = true

    public init(root: String = NSHomeDirectory()) {
        self.config = SftpConfig(host: "localhost", port: 0, user: "local")
    }

    public func connect() async throws {}
    public func disconnect() {}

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

/// 远程 SFTP 客户端骨架：连接与认证由 SSH 传输层注入，
/// 这里定义完整的命令构造与调用契约，便于后续接入 libssh2 / SwiftNIO SSH。
public final class RemoteSftpClient: SftpClientProtocol {
    public let config: SftpConfig
    public private(set) var isConnected = false

    /// 传输层闭包：发送 SFTP 包并返回响应包。由 SSH 子系统实现注入。
    public var sendPacket: ((Data) async throws -> Data)?

    public init(config: SftpConfig) {
        self.config = config
    }

    public func connect() async throws {
        guard sendPacket != nil else { throw SftpError.notConnected }
        isConnected = true
    }

    public func disconnect() {
        isConnected = false
        sendPacket = nil
    }

    public func listDirectory(_ path: String) async throws -> [SftpEntry] {
        guard isConnected else { throw SftpError.notConnected }
        // SSH_FXP_OPENDIR / READDIR 包的构造由传输层完成；
        // 这里给出协议版本初始化占位，避免把未完成实现伪装成可用。
        throw SftpError.protocolError("SFTP READDIR 待传输层接入")
    }

    public func download(remote: String, local: URL, progress: ((Int64, Int64) -> Void)?) async throws {
        guard isConnected else { throw SftpError.notConnected }
        throw SftpError.protocolError("SFTP FETCH 待传输层接入")
    }

    public func upload(local: URL, remote: String, progress: ((Int64, Int64) -> Void)?) async throws {
        guard isConnected else { throw SftpError.notConnected }
        throw SftpError.protocolError("SFTP PUT 待传输层接入")
    }

    public func createDirectory(_ path: String) async throws {
        guard isConnected else { throw SftpError.notConnected }
        throw SftpError.protocolError("SFTP MKDIR 待传输层接入")
    }

    public func remove(_ path: String) async throws {
        guard isConnected else { throw SftpError.notConnected }
        throw SftpError.protocolError("SFTP REMOVE 待传输层接入")
    }

    public func rename(from: String, to: String) async throws {
        guard isConnected else { throw SftpError.notConnected }
        throw SftpError.protocolError("SFTP RENAME 待传输层接入")
    }
}
