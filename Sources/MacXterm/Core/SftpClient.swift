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
    /// 远端 READDIR 的 lstat 属性或本地 isSymbolicLink；递归传输默认跳过符号链接。
    public var isSymbolicLink: Bool

    public var id: String { path }

    public init(path: String, name: String, isDirectory: Bool, size: Int64 = 0, modified: Date? = nil,
                isSymbolicLink: Bool = false) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.isSymbolicLink = isSymbolicLink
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
    case hostKeyRejected

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "未连接"
        case .authFailed: return "认证失败"
        case .keyFailed(let s): return "私钥错误: \(s)"
        case .timeout(let s): return "超时: \(s)"
        case .protocolError(let s): return "协议错误: \(s)"
        case .ioError(let s): return "I/O 错误: \(s)"
        case .cancelled: return "已取消"
        case .hostKeyRejected: return "主机密钥未确认或已变更，连接已取消"
        }
    }
}

/// 续传校验的诚实描述：只核对已存在片段的前缀内容，不宣称整文件已校验。
public enum SftpResumeVerification: Equatable, Sendable {
    case fresh
    case prefixVerified
    case prefixMismatchRestarted
    case metadataOnlyRestarted

    public var message: String {
        switch self {
        case .fresh: return "新建临时文件，从头传输"
        case .prefixVerified: return "已核对续传前缀内容（未校验整文件）"
        case .prefixMismatchRestarted: return "续传前缀与源文件不一致，已丢弃旧临时文件并从头传输"
        case .metadataOnlyRestarted: return "无法核对续传前缀，已丢弃旧临时文件并从头传输"
        }
    }
}

/// 纯本地前缀比较辅助，便于单元测试与上传/下载复用。
enum SftpPartialPrefix {
    static func matches(localData: Data, remotePrefix: Data, offset: Int64 = 0) -> Bool {
        guard offset >= 0, offset <= Int64(localData.count) else { return false }
        let start = Int(offset)
        let end = min(start + remotePrefix.count, localData.count)
        return localData[start..<end] == remotePrefix.prefix(end - start) && end - start == remotePrefix.count
    }

    static func matches(localURL: URL, remotePrefix: Data, offset: Int64 = 0, limit: Int = 32 * 1024) -> Bool {
        guard let file = FileHandle(forReadingAtPath: localURL.path) else { return false }
        defer { try? file.close() }
        guard offset >= 0 else { return false }
        do {
            try file.seek(toOffset: UInt64(offset))
            let expectedCount = min(remotePrefix.count, limit)
            guard let localPrefix = try file.read(upToCount: expectedCount), localPrefix.count == expectedCount else { return false }
            return localPrefix == remotePrefix.prefix(expectedCount)
        } catch { return false }
    }
}

/// 传输失败或取消时如何处理 `.macxterm-part` 临时文件。
public enum SftpPartialPolicy: Equatable, Sendable {
    /// 默认：清理临时文件，不在本地或远端留下半成品。
    case cleanup
    /// 保留临时文件，下次对同一目标传输时从已有字节偏移继续。
    case keepForResume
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
    /// 失败或取消时临时文件策略，默认清理。
    public var partialPolicy: SftpPartialPolicy = .cleanup
    /// 未提供私钥路径和密码时使用 ssh-agent（经系统 ssh 回退）；默认 false 保持原有行为。
    public var useSSHAgent: Bool = false

    public init(host: String, port: UInt16 = 22, user: String,
                password: String? = nil, privateKeyPath: String? = nil,
                privateKeyPassphrase: String? = nil,
                connectTimeout: TimeInterval = 30,
                idleTimeout: TimeInterval = 60,
                retryCount: Int = 1,
                partialPolicy: SftpPartialPolicy = .cleanup,
                useSSHAgent: Bool = false) {
        self.host = host
        self.port = port
        self.user = user
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.privateKeyPassphrase = privateKeyPassphrase
        self.connectTimeout = connectTimeout
        self.idleTimeout = idleTimeout
        self.retryCount = retryCount
        self.partialPolicy = partialPolicy
        self.useSSHAgent = useSSHAgent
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
    private let root: String

    public init(root: String = NSHomeDirectory()) {
        self.root = root
        self.config = SftpConfig(host: "localhost", port: 0, user: "local")
    }

    public func connect() async throws { isConnected = true }
    public func disconnect() { isConnected = false }

    public func listDirectory(_ path: String) async throws -> [SftpEntry] {
        let url = URL(fileURLWithPath: path.isEmpty ? root : path)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let items = try FileManager.default.contentsOfDirectory(at: url,
                                                                includingPropertiesForKeys: keys,
                                                                options: [.skipsHiddenFiles])
        return items.compactMap { item in
            guard let values = try? item.resourceValues(forKeys: Set(keys)) else { return nil }
            return SftpEntry(path: item.path,
                             name: item.lastPathComponent,
                             isDirectory: values.isDirectory ?? false,
                             size: Int64(values.fileSize ?? 0),
                             modified: values.contentModificationDate,
                             isSymbolicLink: values.isSymbolicLink ?? false)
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

protocol SftpProcessTransport: Sendable {
    func send(_ frame: Data) throws
    func waitVersion() async throws
    func request(id: UInt32, frame: Data) async throws -> SFTPResponse
    func abandon(id: UInt32)
    func close()
}

extension SystemSSHSftpTransport: SftpProcessTransport {}

/// 远程 SFTP 客户端：在 P1 的 SSH 连接上打开 `sftp` 子系统，实现 SFTP v3 协议。
///
/// 两种用法：
/// - `RemoteSftpClient(connection:)`：复用已认证的 `SSHConnection`；
/// - `RemoteSftpClient(config:)`：自己按 `SftpConfig` 建立 SSH 连接（密码或 OpenSSH 私钥）。
public final class RemoteSftpClient: SftpClientProtocol {
    public let config: SftpConfig

    /// 连接状态与 NIO 对象统一由 connectionLock 保护，避免跨线程读写竞态。
    public var isConnected: Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        return connectedFlag
    }

    /// 主机密钥策略；默认 `.acceptAny` 便于本地使用，生产请显式 pin 或改 `.custom`。
    public var hostKeyPolicy: HostKeyPolicy = .acceptAny
    public var connectTimeout: TimeInterval
    public var idleTimeout: TimeInterval
    public var retryCount: Int
    /// 失败或取消时临时文件的处置策略；成功时临时文件总是被原子替换或删除。
    public var partialPolicy: SftpPartialPolicy = .cleanup
    /// 续传前缀核对结果通知（不泄露口令/密钥路径）；供 UI 显示“已核对续传前缀/前缀不一致已重传”。
    public var onResumeVerification: ((SftpResumeVerification) -> Void)?
    /// 系统 ssh 回退（RSA 私钥、ssh-agent、bcrypt 加密私钥）的主机密钥确认闭包，入参为首选主机密钥的 SHA256 指纹。
    /// 确认通过后只信任并写入这一个密钥。未设置时按 hostKeyPolicy 处理：acceptAny 接受首个，pinned 必须命中首个密钥，custom 拒绝。
    public var hostKeyConfirmation: ((String) -> Bool)?
    /// 系统回退链中跳板机的主机密钥确认：入参为单跳结构（真实 host/port/user 与首选密钥），
    /// 供面板展示真实跳板身份；未设置时跳板按 hostKeyPolicy 处理。
    public var hostKeyJumpConfirmation: ((SystemSSHSupport.SystemSSHHostKeyConfirmationHop) -> Bool)?

    private let sshConnection: SSHConnection?
    private var ownedConnection: SSHConnection?
    private var childChannel: Channel?
    private var handler: SFTPClientHandler?
    private var eventLoop: EventLoop?
    private var sandbox: SFTPChannel?
    private var processTransport: SftpProcessTransport?
    private var connectedFlag = false
    /// 连接会话标识：每次成功建连随机生成、断开清空；SFTP 传输记录用它区分不同连接上的同名路径。
    private var connectionIDValue: UUID?
    private let connectionLock = NSLock()
    private var nextRequestID: UInt32 = 1
    private let stateQueue = DispatchQueue(label: "macxterm.sftp.state")
    private let stateLock = NSLock()
    private var operationEpoch: UInt64 = 1
    private var cancelledEpoch: UInt64 = 0
    private var cancelRequested = false
    private var activeWaits: [UInt64: WaitCancellable] = [:]
    private var nextWaitID: UInt64 = 0

    /// 分块大小（SFTP v3 常用 32KB，避免超出服务端包上限）。
    public var chunkSize: Int = 32 * 1024

    public init(config: SftpConfig) {
        self.config = config
        self.sshConnection = nil
        self.connectTimeout = config.connectTimeout
        self.idleTimeout = config.idleTimeout
        self.retryCount = config.retryCount
        self.partialPolicy = config.partialPolicy
    }

    convenience init(config: SftpConfig, connectedTransport: SftpProcessTransport) {
        self.init(config: config)
        processTransport = connectedTransport
        sandbox = SFTPChannel(eventLoop: nil, channel: nil, handler: nil, process: connectedTransport)
        connectedFlag = true
        connectionIDValue = UUID()
    }

    /// 当前连接会话标识；未连接时为 nil。重试等安全校验用它确认仍是原连接。
    public var connectionID: UUID? {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        return connectionIDValue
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
        stateLock.lock()
        cancelRequested = true
        cancelledEpoch = operationEpoch
        let waiters = Array(activeWaits.values)
        activeWaits.removeAll()
        stateLock.unlock()
        for waiter in waiters { waiter.cancel() }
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
        if sshConnection == nil {
            let method = try makeAuthMethod()
            let sshConfig = SSHConfig(host: config.host, port: config.port, user: config.user,
                                      authMethod: method, timeout: connectTimeout)
            if let plan = SystemSSHSupport.systemSSHAuthentication(for: method) {
                try await connectViaSystemSSH(sshConfig: sshConfig, plan: plan)
                return
            }
        }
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
            withConnectionLock { ownedConnection = connection }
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
            takeOwnedConnection()?.close()
            throw error
        }
        let handler = SFTPClientHandler()
        let sandbox = SFTPChannel(eventLoop: channel.eventLoop, channel: channel, handler: handler, process: nil)
        do {
            try await openSubsystem(channel: channel, handler: handler)
            try await requestVersion(sandbox: sandbox)
            try checkCancelled()
        } catch {
            try? await closeChannel(channel)
            takeOwnedConnection()?.close()
            throw error
        }
        withConnectionLock {
            self.childChannel = channel
            self.handler = handler
            self.eventLoop = channel.eventLoop
            self.sandbox = sandbox
            connectedFlag = true
            connectionIDValue = UUID()
        }
    }

    public func disconnect() {
        cancel()
        connectionLock.lock()
        connectedFlag = false
        connectionIDValue = nil
        let channel = childChannel
        childChannel = nil
        handler = nil
        eventLoop = nil
        sandbox = nil
        let owned = ownedConnection
        ownedConnection = nil
        let process = processTransport
        processTransport = nil
        connectionLock.unlock()
        if let channel {
            let loop = channel.eventLoop
            loop.execute { channel.close(promise: nil) }
        }
        process?.close()
        owned?.close()
    }

    /// 系统 ssh 回退连接：ssh-keyscan 取主机密钥 → 用户确认指纹 → 启动 `ssh -s <host> sftp`。
    private func connectViaSystemSSH(sshConfig: SSHConfig, plan: SystemSSHAuthPlan) async throws {
        let material: SystemSSHSupport.SystemSSHHostKeyMaterial
        do {
            material = try await SystemSSHSupport.prepareGroupedHostKeys(
                config: sshConfig,
                authPlan: plan,
                confirmation: { [self] hop in confirmSystemHostKeyHop(hop) },
                keySelection: { [self] _, _, keys in
                    // 目标主机与 ProxyJump 跳板机同策略：只信任首选密钥，不信任同批未确认的其他算法。
                    guard let preferred = preferredSystemSSHHostKey(keys) else { throw SftpError.hostKeyRejected }
                    return [preferred]
                })
        } catch let error as SSHError where error == .hostKeyRejected {
            // 面板与调用方按 SftpError 判定主机密钥被拒绝；系统回退内部错误必须映射回同一契约。
            throw SftpError.hostKeyRejected
        }
        guard let trustedKey = material.entries.first?.keys.first else {
            SystemSSHSupport.cleanupHostKeyMaterial(material)
            throw SftpError.hostKeyRejected
        }
        // 只把用户实际确认（或 pinned 命中）的那一个密钥写入临时 known_hosts，绝不信任同批未确认的其他密钥。
        let transport = try SystemSSHSftpTransport(config: sshConfig, hostKeys: [trustedKey], material: material)
        let sandbox = SFTPChannel(eventLoop: nil, channel: nil, handler: nil, process: transport)
        do {
            try await requestVersion(sandbox: sandbox)
            try checkCancelled()
        } catch {
            transport.close()
            throw error
        }
        withConnectionLock {
            self.processTransport = transport
            self.sandbox = sandbox
            connectedFlag = true
            connectionIDValue = UUID()
        }
    }

    /// 逐跳确认主机密钥：最终目标走 hostKeyConfirmation 的单指纹契约，跳板走 hostKeyJumpConfirmation
    /// （携带真实 host/port/user，绝不从展示文案反向解析身份）；未设置回调时按 hostKeyPolicy 判定。
    /// keySelection 已把每跳收敛为唯一首选密钥；custom 无法取得 NIOSSH 公钥，拒绝。
    func confirmSystemHostKeyHop(_ hop: SystemSSHSupport.SystemSSHHostKeyConfirmationHop) -> Bool {
        guard !hop.keys.isEmpty else { return false }
        switch hop.role {
        case .finalTarget:
            if let confirmation = hostKeyConfirmation {
                // 确认回调的契约是展示首选指纹本身（默认弹窗模板把入参直接拼进指纹文案）。
                return hop.keys.allSatisfy { key in confirmOnMain { confirmation(key.fingerprint) } }
            }
        case .jump:
            if let confirmation = hostKeyJumpConfirmation {
                return confirmOnMain { confirmation(hop) }
            }
        }
        switch hostKeyPolicy {
        case .acceptAny:
            return true
        case .pinned(let fingerprints):
            return hop.keys.allSatisfy { fingerprints.contains($0.fingerprint) }
        case .custom:
            return false
        }
    }

    /// 确认闭包可能弹出 NSAlert，必须同步切到主线程执行。
    private func confirmOnMain(_ body: () -> Bool) -> Bool {
        if Thread.isMainThread { return body() }
        var approved = false
        DispatchQueue.main.sync { approved = body() }
        return approved
    }

    private func preferredSystemSSHHostKey(_ keys: [HostKeyLine]) -> HostKeyLine? {
        guard let first = keys.first else { return nil }
        // 设置了交互确认回调时首选密钥交由用户逐跳确认决定（面板 .custom 策略不走 NIOSSH 校验）；
        // 未设置回调时才按策略筛选：pinned 必须命中首选密钥，custom 拒绝。
        if hostKeyConfirmation != nil || hostKeyJumpConfirmation != nil { return first }
        switch hostKeyPolicy {
        case .acceptAny: return first
        case .pinned(let fingerprints): return fingerprints.contains(first.fingerprint) ? first : nil
        case .custom: return nil
        }
    }

    private func withConnectionLock<T>(_ body: () -> T) -> T {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        return body()
    }

    private func takeOwnedConnection() -> SSHConnection? {
        withConnectionLock {
            let owned = ownedConnection
            ownedConnection = nil
            return owned
        }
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
                            modified: attrs.modified,
                            isSymbolicLink: attrs.isSymbolicLink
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

    /// 下载到 `<目标>.macxterm-part` 临时文件：已有临时文件时从偏移续传，完成后原子替换目标；
    /// 失败或取消时按 partialPolicy 清理或保留临时文件。
    public func download(remote: String, local: URL, progress: ((Int64, Int64) -> Void)?) async throws {
        beginOperation()
        let sandbox = try requireSandbox()
        let attributes = try? await lstat(remote, sandbox: sandbox)
        let expectedSize: Int64?
        if let attributes, attributes.flags.contains(.size),
           attributes.permissions & 0xF000 == 0 || attributes.isRegularFile {
            guard let size = Int64(exactly: attributes.size) else {
                throw SftpError.ioError("远端文件过大")
            }
            expectedSize = size
        } else {
            expectedSize = nil
        }
        let total = expectedSize ?? 0
        let fm = FileManager.default
        let partURL = URL(fileURLWithPath: local.path + ".macxterm-part")
        let handle = try await openHandle(open: remote, flags: [.read], sandbox: sandbox)
        // 只有确认是我们可拥有的普通临时文件（新建，或已存在的普通文件）才允许续写与清理；
        // 同名目录、符号链接或其他类型一律拒绝，绝不跟随或删除。
        var ownsPart = false
        var needsRemoteClose = true
        do {
            var received: Int64 = 0
            let existingAttrs = try? fm.attributesOfItem(atPath: partURL.path)
            if let attrs = existingAttrs {
                guard (attrs[.type] as? FileAttributeType) == .typeRegular else {
                    throw SftpError.ioError("临时文件路径已被非普通文件占用: \(partURL.path)")
                }
                ownsPart = true
                if let existing = (attrs[.size] as? NSNumber)?.int64Value { received = existing }
            } else {
                guard fm.createFile(atPath: partURL.path, contents: nil) else {
                    throw SftpError.ioError("无法创建临时文件: \(partURL.path)")
                }
                ownsPart = true
            }
            // 临时文件比远端还大或远端大小未知时不冒险续传，从头开始。
            if received > 0 && (total <= 0 || received > total) {
                received = 0
                onResumeVerification?(.metadataOnlyRestarted)
            } else if received > 0 {
                let checkLength = Int(min(received, Int64(chunkSize)))
                let remotePrefixResponse = try await send(
                    { SFTPWire.encodeRead(id: $0, handle: handle, offset: 0, length: UInt32(checkLength)) },
                    sandbox: sandbox, retryOnTimeout: true)
                let remotePrefix: Data?
                switch remotePrefixResponse {
                case .data(_, let chunk): remotePrefix = chunk
                case .status(_, .eof, _): remotePrefix = Data()
                default: remotePrefix = nil
                }
                if case .data = remotePrefixResponse, let prefix = remotePrefix,
                   SftpPartialPrefix.matches(localURL: partURL, remotePrefix: prefix) {
                    onResumeVerification?(.prefixVerified)
                } else {
                    received = 0
                    onResumeVerification?(remotePrefix == nil ? .metadataOnlyRestarted : .prefixMismatchRestarted)
                }
            } else {
                onResumeVerification?(.fresh)
            }
            guard let file = FileHandle(forWritingAtPath: partURL.path) else {
                throw SftpError.ioError("无法写入本地临时文件: \(partURL.path)")
            }
            var needsLocalClose = true
            defer { if needsLocalClose { try? file.close() } }
            try file.truncate(atOffset: UInt64(received))
            try file.seek(toOffset: UInt64(received))
            progress?(received, max(total, received))
            while true {
                try checkCancelled()
                let response = try await send(
                    { SFTPWire.encodeRead(id: $0, handle: handle, offset: UInt64(received), length: UInt32(chunkSize)) },
                    sandbox: sandbox, retryOnTimeout: true)
                var done = false
                switch response {
                case .data(_, let chunk):
                    if chunk.isEmpty {
                        // 某些服务端用空 DATA 表示读完；保守按 EOF 处理避免死循环。
                        done = true
                    } else {
                        try file.write(contentsOf: chunk)
                        received += Int64(chunk.count)
                        progress?(received, max(total, received))
                    }
                case .status(_, .eof, _):
                    done = true
                case .status(_, let code, let message):
                    throw SftpError.protocolError(message.isEmpty ? "READ 失败: \(code.desc)" : message)
                default:
                    throw SftpError.protocolError("READ 响应类型无效")
                }
                if done { break }
            }
            if let expectedSize, received != expectedSize {
                throw SftpError.protocolError("下载长度不符：预计 \(expectedSize) 字节，收到 \(received) 字节")
            }
            needsRemoteClose = false
            try await closeHandle(handle, sandbox: sandbox)
            needsLocalClose = false
            try file.close()
            try checkCancelled()
            if fm.fileExists(atPath: local.path) {
                _ = try fm.replaceItemAt(local, withItemAt: partURL)
            } else {
                try fm.moveItem(at: partURL, to: local)
            }
            progress?(received, max(total, received))
        } catch {
            if needsRemoteClose { closeHandleBestEffort(handle, sandbox: sandbox) }
            if ownsPart && partialPolicy == .cleanup { try? fm.removeItem(at: partURL) }
            throw error
        }
    }

    /// 上传到 `<远端>.macxterm-part` 临时文件：已存在且小于本地文件时从远端临时文件大小续写，完成后原子重命名；
    /// 临时文件大于等于本地文件或非普通文件时不续传（前者删除重写，后者拒绝）；
    /// 失败或取消时按 partialPolicy 清理或保留远端临时文件。
    public func upload(local: URL, remote: String, progress: ((Int64, Int64) -> Void)?) async throws {
        beginOperation()
        let sandbox = try requireSandbox()
        guard let data = FileManager.default.contents(atPath: local.path) else {
            throw SftpError.ioError("无法读取本地文件: \(local.path)")
        }
        let total = Int64(data.count)
        let partPath = remote + ".macxterm-part"
        let cleanupTimeout = min(idleTimeout, 10)
        var sent: Int64 = 0
        var ownsRemotePart = false
        if let attrs = try? await lstat(partPath, sandbox: sandbox) {
            guard attrs.isRegularFile else {
                throw SftpError.ioError("远端临时文件路径已被非普通文件占用: \(partPath)")
            }
            let partSize = Int64(truncatingIfNeeded: attrs.size)
            if partSize > 0 && partSize < total {
                let checkLength = Int(min(partSize, Int64(chunkSize)))
                let readHandle = try await openHandle(open: partPath, flags: [.read], sandbox: sandbox)
                defer { Task { try? await closeHandle(readHandle, sandbox: sandbox) } }
                let prefixResponse = try await send(
                    { SFTPWire.encodeRead(id: $0, handle: readHandle, offset: 0, length: UInt32(checkLength)) },
                    sandbox: sandbox, retryOnTimeout: true)
                switch prefixResponse {
                case .data(_, let chunk) where SftpPartialPrefix.matches(localData: data, remotePrefix: chunk):
                    sent = partSize
                    ownsRemotePart = true
                    onResumeVerification?(.prefixVerified)
                case .data:
                    onResumeVerification?(.prefixMismatchRestarted)
                    _ = try? await send({ SFTPWire.encodeRemove(id: $0, path: partPath) },
                                        sandbox: sandbox, ignoreCancellation: true, timeout: cleanupTimeout)
                default:
                    onResumeVerification?(.metadataOnlyRestarted)
                    _ = try? await send({ SFTPWire.encodeRemove(id: $0, path: partPath) },
                                        sandbox: sandbox, ignoreCancellation: true, timeout: cleanupTimeout)
                }
            } else if partSize == 0 {
                ownsRemotePart = true
                onResumeVerification?(.fresh)
            } else {
                onResumeVerification?(.metadataOnlyRestarted)
                // partSize >= total：旧临时文件可能属于别的版本（或比本地还大），绝不能直接提交；
                // 删除后从头写。
                _ = try? await send({ SFTPWire.encodeRemove(id: $0, path: partPath) },
                                    sandbox: sandbox, ignoreCancellation: true, timeout: cleanupTimeout)
                ownsRemotePart = false
            }
        }
        var handle: Data
        do {
            handle = try await openHandle(open: partPath,
                                          flags: sent > 0 ? [.write] : [.write, .creat, .trunc],
                                          sandbox: sandbox)
        } catch {
            guard sent > 0 else { throw error }
            try checkCancelled()
            guard partialPolicy == .cleanup else { throw error }
            // 已有临时文件无法续写：清理后从头开始。
            _ = try? await send({ SFTPWire.encodeRemove(id: $0, path: partPath) },
                                sandbox: sandbox, ignoreCancellation: true, timeout: cleanupTimeout)
            sent = 0
            ownsRemotePart = false
            handle = try await openHandle(open: partPath, flags: [.write, .creat, .trunc], sandbox: sandbox)
        }
        ownsRemotePart = true
        var needsRemoteClose = true
        do {
            progress?(sent, total)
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
            needsRemoteClose = false
            try await closeHandle(handle, sandbox: sandbox)
            try checkCancelled()
            try await commitPartial(partPath: partPath, remote: remote, sandbox: sandbox)
        } catch {
            if needsRemoteClose { closeHandleBestEffort(handle, sandbox: sandbox) }
            if ownsRemotePart && partialPolicy == .cleanup {
                _ = try? await send({ SFTPWire.encodeRemove(id: $0, path: partPath) },
                                    sandbox: sandbox, ignoreCancellation: true, timeout: cleanupTimeout)
            }
            throw error
        }
        if total == 0 { progress?(0, 0) }
    }

    /// 优先用 OpenSSH posix-rename 原子覆盖目标。服务端不支持该扩展时退回标准 RENAME：
    /// 目标不存在则直接成功；目标已存在则先把旧文件改名为随机备份、再改名临时文件，成功后删除备份，
    /// 任一步失败都尽力把备份恢复回目标——绝不先删除旧目标，也不宣称该回退路径是原子的。
    private func commitPartial(partPath: String, remote: String, sandbox: SFTPChannel) async throws {
        let timeout = min(idleTimeout, 10)
        let extended = try await send({ SFTPWire.encodePosixRename(id: $0, from: partPath, to: remote) },
                                      sandbox: sandbox, ignoreCancellation: true, timeout: timeout)
        if case .status(_, .ok, _) = extended { return }
        let response = try await send({ SFTPWire.encodeRename(id: $0, from: partPath, to: remote) },
                                      sandbox: sandbox, ignoreCancellation: true, timeout: timeout)
        switch response {
        case .status(_, .ok, _):
            return
        case .status(_, _, let message):
            // 只有目标确实存在且是普通文件时才走备份-替换-回滚；其他失败原样抛出。
            guard let existing = try? await lstat(remote, sandbox: sandbox), existing.isRegularFile else {
                throw SftpError.protocolError(message.isEmpty ? "RENAME 失败" : message)
            }
            let backup = remote + ".macxterm-backup-" + String(UUID().uuidString.prefix(8))
            let backupResponse = try await send({ SFTPWire.encodeRename(id: $0, from: remote, to: backup) },
                                                sandbox: sandbox, ignoreCancellation: true, timeout: timeout)
            guard case .status(_, .ok, _) = backupResponse else {
                throw SftpError.protocolError("目标已存在且服务端不支持原子覆盖，备份旧文件失败；原目标未改动")
            }
            var replaced = false
            do {
                let retry = try await send({ SFTPWire.encodeRename(id: $0, from: partPath, to: remote) },
                                           sandbox: sandbox, ignoreCancellation: true, timeout: timeout)
                if case .status(_, .ok, _) = retry { replaced = true }
            } catch {
                replaced = false
            }
            if replaced {
                _ = try? await send({ SFTPWire.encodeRemove(id: $0, path: backup) },
                                    sandbox: sandbox, ignoreCancellation: true, timeout: timeout)
                return
            }
            let restored = (try? await send({ SFTPWire.encodeRename(id: $0, from: backup, to: remote) },
                                            sandbox: sandbox, ignoreCancellation: true, timeout: timeout)).flatMap { response -> Bool? in
                if case .status(_, .ok, _) = response { return true }
                return false
            }
            let notice = restored == true
                ? "替换目标失败，已恢复原文件"
                : "替换目标失败且恢复原文件失败，请手动从备份 \(backup) 恢复"
            throw SftpError.protocolError(notice)
        default:
            throw SftpError.protocolError("RENAME 响应类型无效")
        }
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
        let eventLoop: EventLoop?
        let channel: Channel?
        let handler: SFTPClientHandler?
        let process: SftpProcessTransport?
    }

    private func requireSandbox() throws -> SFTPChannel {
        let current: SFTPChannel? = withConnectionLock { connectedFlag ? sandbox : nil }
        guard let current else { throw SftpError.notConnected }
        return current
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

    /// 每个等待者独立登记：取消时全部唤醒，先完成者只移除自己的槽位。
    private func registerWait(_ waiter: WaitCancellable) -> UInt64 {
        stateLock.lock()
        nextWaitID &+= 1
        let id = nextWaitID
        activeWaits[id] = waiter
        stateLock.unlock()
        return id
    }

    private func clearWait(_ id: UInt64) {
        stateLock.lock()
        activeWaits.removeValue(forKey: id)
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
        let waitID = registerWait(box)
        box.setOnFinish { [weak self] in self?.clearWait(waitID) }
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
        let waitID = registerWait(box)
        box.setOnFinish { [weak self] in self?.clearWait(waitID) }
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
            let waitID = registerWait(box)
            box.setOnFinish { [weak self] in self?.clearWait(waitID) }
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
            let limit = timeout ?? idleTimeout
            do {
                if let process = sandbox.process {
                    return try await waitForProcess(process, id: id, frame: makeFrame(id), timeout: limit,
                                                    ignoreCancellation: ignoreCancellation)
                }
                guard let handler = sandbox.handler, let eventLoop = sandbox.eventLoop, let channel = sandbox.channel else {
                    throw SftpError.notConnected
                }
                let future = handler.request(id: id, frame: makeFrame(id), eventLoop: eventLoop, channel: channel)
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
            // 此处先解析一次，尽早给出私钥/口令的明确中文错误。bcrypt 加密私钥交给系统 ssh 回退解密。
            do {
                _ = try OpenSSHKey.parse(path: keyPath, passphrase: config.privateKeyPassphrase)
            } catch SSHError.keyLoadFailed(let message)
                where SystemSSHSupport.isBcryptPassphraseUnsupported(message) && !(config.privateKeyPassphrase ?? "").isEmpty {
                return .privateKey(path: keyPath, passphrase: config.privateKeyPassphrase)
            } catch {
                throw SftpError.keyFailed(error.localizedDescription)
            }
            return .privateKey(path: keyPath, passphrase: config.privateKeyPassphrase)
        }
        if let password = config.password, !password.isEmpty {
            return .password(password)
        }
        if config.useSSHAgent {
            return .sshAgent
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
        if let process = sandbox.process {
            try process.send(SFTPWire.encodeInit())
            try await waitVersionForProcess(process, timeout: connectTimeout)
            return
        }
        guard let handler = sandbox.handler, let eventLoop = sandbox.eventLoop, let channel = sandbox.channel else {
            throw SftpError.notConnected
        }
        let versionFuture = handler.waitVersion(eventLoop: eventLoop)
        handler.send(SFTPWire.encodeInit(), eventLoop: eventLoop, channel: channel)
        try await waitForFuture(versionFuture, timeout: connectTimeout, message: "等待 SFTP 版本协商超时")
    }

    /// 把进程传输的异步请求包装成与 NIO future 相同的超时/取消语义。
    private func waitForProcess(_ transport: SftpProcessTransport, id: UInt32, frame: Data,
                                timeout: TimeInterval, ignoreCancellation: Bool) async throws -> SFTPResponse {
        if !ignoreCancellation { try checkCancelled() }
        let box = PendingWait<SFTPResponse>(timeout: timeout,
                                            timeoutMessage: "SFTP 请求超过 \(Int(timeout)) 秒无响应")
        if !ignoreCancellation {
            let waitID = registerWait(box)
            box.setOnFinish { [weak self] in self?.clearWait(waitID) }
        }
        let task = Task.detached {
            do {
                box.finish(.success(try await transport.request(id: id, frame: frame)))
            } catch {
                box.finish(.failure(Self.mapProcessError(error)))
            }
        }
        defer {
            task.cancel()
            transport.abandon(id: id)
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

    /// 进程传输抛出的 SSHError 保留语义：主机密钥拒绝与认证失败不降级成普通 I/O 错误。
    private static func mapProcessError(_ error: Error) -> Error {
        if error is SftpError { return error }
        guard let ssh = error as? SSHError else { return SftpError.ioError("\(error)") }
        switch ssh {
        case .hostKeyRejected: return SftpError.hostKeyRejected
        case .authenticationFailed: return SftpError.authFailed
        case .timeout: return SftpError.timeout("SSH 连接超时")
        case .notConnected: return SftpError.notConnected
        case .invalidConfig(let m), .connectFailed(let m), .channelFailed(let m), .keyLoadFailed(let m), .unsupported(let m):
            return SftpError.ioError(m.isEmpty ? "\(ssh)" : m)
        }
    }

    private func waitVersionForProcess(_ transport: SftpProcessTransport, timeout: TimeInterval) async throws {
        let box = PendingWait<Void>(timeout: timeout, timeoutMessage: "等待 SFTP 版本协商超时")
        let waitID = registerWait(box)
        box.setOnFinish { [weak self] in self?.clearWait(waitID) }
        let task = Task.detached {
            do {
                try await transport.waitVersion()
                box.finish(.success(()))
            } catch {
                box.finish(.failure(Self.mapProcessError(error)))
            }
        }
        defer { task.cancel() }
        _ = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.attach(continuation: continuation) { [weak self] in !(self?.isCancelledNow() ?? true) }
            }
        } onCancel: {
            box.cancel()
        }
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
        let response = try await send({ SFTPWire.encodeClose(id: $0, handle: handle) },
                                      sandbox: sandbox, ignoreCancellation: true,
                                      timeout: min(idleTimeout, 10))
        try expectOK(response, operation: "CLOSE")
    }

    private func closeHandleBestEffort(_ handle: Data, sandbox: SFTPChannel) {
        let id = nextID()
        if let process = sandbox.process {
            Task.detached { _ = try? await process.request(id: id, frame: SFTPWire.encodeClose(id: id, handle: handle)) }
            return
        }
        guard let handler = sandbox.handler, let eventLoop = sandbox.eventLoop, let channel = sandbox.channel else { return }
        handler.send(SFTPWire.encodeClose(id: id, handle: handle), eventLoop: eventLoop, channel: channel)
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
    private var onFinish: (() -> Void)?

    /// 注册完成回调；若等待已在注册前落定（例如极快的 future），立即补调用清理槽位。
    func setOnFinish(_ callback: @escaping () -> Void) {
        lock.lock()
        if outcome != nil {
            lock.unlock()
            callback()
            return
        }
        onFinish = callback
        lock.unlock()
    }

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
