import Foundation
import Darwin

/// 需要走系统 `/usr/bin/ssh` 的认证方案。
public enum SystemSSHAuthPlan: Equatable, Sendable {
    case agent
    case rsaPrivateKey(path: String)
    /// bcrypt 加密私钥：口令只允许经 askpass 通道传递，不得进入 argv/env 值/日志/临时文件。
    case encryptedPrivateKey(path: String, passphrase: String)

    public var keyPath: String? {
        switch self {
        case .agent: return nil
        case .rsaPrivateKey(let path), .encryptedPrivateKey(let path, _): return path
        }
    }

    public var passphrase: String? {
        guard case .encryptedPrivateKey(_, let passphrase) = self, !passphrase.isEmpty else { return nil }
        return passphrase
    }

    public var needsAskpass: Bool { passphrase != nil }
}

/// ssh-keyscan 返回并经校验的主机公钥行。
public struct HostKeyLine: Equatable, Hashable, Sendable {
    public let keyType: String
    public let base64: String
    public let blob: Data
    public let fingerprint: String

    public init(keyType: String, base64: String, blob: Data, fingerprint: String) {
        self.keyType = keyType
        self.base64 = base64
        self.blob = blob
        self.fingerprint = fingerprint
    }

    public var publicKeyLine: String { "\(keyType) \(base64)" }
}

/// 系统 SSH 回退的共享基础设施：认证判定、主机密钥确认材料、参数/环境构造、askpass 通道与退出码映射。
/// 终端会话（`SystemSSHSession`）与 SFTP 回退都复用这里的纯函数。
public enum SystemSSHSupport {
    public static let sshExecutable = "/usr/bin/ssh"
    public static let sshKeyscanExecutable = "/usr/bin/ssh-keyscan"
    /// 旧版 askpass pipe 协议约定的固定 fd（真实 OpenSSH 会关闭 fd>=3，当前传输走 AF_UNIX socket）。
    public static let askpassFD: Int32 = 9
    public static let askpassSocketEnvironmentKey = "MACXTERM_ASKPASS_SOCKET"
    /// 旧版 pipe-fd 协议的变量名，保留用于纯函数 readAskpass(fd:) 与子模式兼容；真实 OpenSSH 会在 exec askpass 前关闭 fd>=3。
    public static let askpassFDEnvironmentKey = "MACXTERM_ASKPASS_FD"
    public static let askpassExecutableEnvironmentKey = "SSH_ASKPASS"
    public static let askpassRequireEnvironmentKey = "SSH_ASKPASS_REQUIRE"

    private static let askpassMaxPassphraseBytes = 4096
    private static let askpassReadLimit = 64 * 1024
    private static let allowedHostKeyTypes: Set<String> = [
        "ssh-ed25519",
        "ecdsa-sha2-nistp256",
        "ecdsa-sha2-nistp384",
        "ecdsa-sha2-nistp521",
        "ssh-rsa",
    ]
    private static let inheritedEnvironmentKeys = [
        "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES", "LANGUAGE",
        "TMPDIR", "PATH", "SHELL",
    ]

    // MARK: - 认证路径判定

    /// 返回需要系统 SSH 的认证方案；返回 nil 表示继续走纯 Swift NIOSSH 路径。
    /// 纯 Swift 路径现已覆盖：密码、明文/口令 bcrypt 的 Ed25519/ECDSA/RSA 私钥
    /// （aes128-ctr、aes192-ctr、aes256-ctr、aes128-cbc、aes192-cbc、aes256-cbc、3des-cbc、
    /// aes128-gcm@openssh.com、aes256-gcm@openssh.com）、ssh-agent。
    /// 仅当 bcrypt 私钥使用了尚未实现的加密算法（chacha20-poly1305@openssh.com）
    /// 且提供了口令时，仍返回 `.encryptedPrivateKey` 交由系统 ssh 的 askpass 处理；口令错误/缺失等其他错误
    /// 不在这里改写，调用方回到 NIOSSH 路径后会原样抛出。
    public static func systemSSHAuthentication(for authMethod: SSHAuthMethod) -> SystemSSHAuthPlan? {
        switch authMethod {
        case .sshAgent:
            return nil
        case .password, .custom:
            return nil
        case .privateKey(let path, let passphrase):
            do {
                _ = try OpenSSHKey.parse(path: path, passphrase: passphrase)
                return nil
            } catch SSHError.keyLoadFailed(let message) where isBcryptPassphraseUnsupported(message) {
                guard let passphrase, !passphrase.isEmpty else { return nil }
                return .encryptedPrivateKey(path: path, passphrase: passphrase)
            } catch {
                return nil
            }
        }
    }

    /// 仅当私钥为纯 Swift 尚未支持的 bcrypt 加密算法且带口令时返回 true；其余认证方式均走纯 Swift NIOSSH。
    public static func requiresSystemSSH(_ authMethod: SSHAuthMethod) -> Bool {
        systemSSHAuthentication(for: authMethod) != nil
    }

    static func isBcryptPassphraseUnsupported(_ message: String) -> Bool {
        let lower = message.lowercased()
        guard lower.contains("bcrypt") else { return false }
        return lower.contains("暂不支持") || lower.contains("未实现") || lower.contains("unsupported")
            || lower.contains("not implemented") || lower.contains("not supported")
    }

    // MARK: - 配置校验

    static func validateConfig(_ config: SSHConfig) throws {
        guard config.isComplete else {
            throw SSHError.invalidConfig("host/port/user 不完整")
        }
        guard config.timeout.isFinite else {
            throw SSHError.invalidConfig("timeout 无效")
        }
        try validateHost(config.host)
        let userScalars = config.user.unicodeScalars
        guard !userScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == "\u{0}" }) else {
            throw SSHError.invalidConfig("user 含控制字符")
        }
    }

    private static func validateHost(_ host: String) throws {
        guard !host.isEmpty else { throw SSHError.invalidConfig("host 为空") }
        for scalar in host.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
                || scalar == "\u{0}" {
                throw SSHError.invalidConfig("host 含空白或控制字符")
            }
            // known_hosts 首字段是模式列表，避免把配置的主机名当作通配模式解释。
            if "*?!,#\"".unicodeScalars.contains(scalar) {
                throw SSHError.invalidConfig("host 含 known_hosts 保留字符")
            }
        }
    }

    static func posixErrorMessage(_ code: Int32 = errno) -> String {
        String(cString: strerror(code))
    }

    // MARK: - 主机密钥：ssh-keyscan / 解析 / 临时 known_hosts

    static func keyscanTimeoutSeconds(_ timeout: TimeInterval) -> Int {
        let raw = timeout.isFinite ? timeout : 1
        return min(max(1, Int(raw.rounded(.up))), 86_400)
    }

    public static func makeKeyscanArguments(config: SSHConfig) -> [String] {
        let timeout = keyscanTimeoutSeconds(config.timeout)
        return [
            "-p", String(config.port),
            "-T", String(timeout),
            "-t", "ed25519,ecdsa,rsa",
            "--", config.host,
        ]
    }

    /// 用 `/usr/bin/ssh-keyscan` 探测主机公钥（不写 known_hosts、不认证）。
    /// 当显式设置 `MACXTERM_SSH_CONFIG` 指向隔离配置文件时，按白名单解析并生成临时 `-F` 配置；
    /// 默认不读取用户真实 `~/.ssh/config`，不触碰用户 SSH 配置。
    public static func resolvedTargetIfOptedIn(config: SSHConfig) throws -> (SSHResolvedTarget, URL)? {
        guard let rawPath = ProcessInfo.processInfo.environment["MACXTERM_SSH_CONFIG"], !rawPath.isEmpty else { return nil }
        let url = URL(fileURLWithPath: rawPath)
        let text: String
        do {
            text = try SSHConfigWhitelist.readIsolatedConfig(at: url)
        } catch {
            throw SSHError.invalidConfig("MACXTERM_SSH_CONFIG 配置读取失败: \(error.localizedDescription)")
        }
        let resolved = try SSHConfigWhitelist.resolve(host: config.host, user: config.user,
                                                       port: config.port, configText: text)
        return (resolved, url)
    }

    public static func fetchHostKeys(host: String, port: UInt16, timeout: TimeInterval = 30) async throws -> [HostKeyLine] {
        try validateHost(host)
        guard port > 0 else { throw SSHError.invalidConfig("端口无效") }
        let arguments = [sshKeyscanExecutable,
            "-p", String(port),
            "-T", String(keyscanTimeoutSeconds(timeout)),
            "-t", "ed25519,ecdsa,rsa",
            "--", host]
        let effectiveTimeout = max(3.0, Double(keyscanTimeoutSeconds(timeout)) * 3.0 + 2.0)
        return try await Task.detached(priority: .userInitiated) { () throws -> [HostKeyLine] in
            let result = try runKeyscan(arguments: Array(arguments.dropFirst()), timeout: effectiveTimeout)
            let keys = parseHostKeyLines(result.stdout)
            guard !keys.isEmpty else {
                let detail = diagnosticSummary(result.stderr, fallback: "ssh-keyscan 未返回可用主机密钥（状态码 \(result.status)）")
                throw SSHError.connectFailed("无法获取主机密钥：\(detail)")
            }
            return keys
        }.value
    }

    public static func fetchHostKeys(config: SSHConfig) async throws -> [HostKeyLine] {
        try validateConfig(config)
        let arguments = makeKeyscanArguments(config: config)
        let timeout = max(3.0, Double(keyscanTimeoutSeconds(config.timeout)) * 3.0 + 2.0)
        return try await Task.detached(priority: .userInitiated) { () throws -> [HostKeyLine] in
            let result = try runKeyscan(arguments: arguments, timeout: timeout)
            let keys = parseHostKeyLines(result.stdout)
            guard !keys.isEmpty else {
                let detail = diagnosticSummary(result.stderr, fallback: "ssh-keyscan 未返回可用主机密钥（状态码 \(result.status)）")
                throw SSHError.connectFailed("无法获取主机密钥：\(detail)")
            }
            return keys
        }.value
    }

    private struct KeyscanResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private final class ProcessCapture: @unchecked Sendable {
        private let lock = NSLock()
        private var stdoutData = Data()
        private var stderrData = Data()

        func setStdout(_ data: Data) {
            lock.lock(); stdoutData = data; lock.unlock()
        }

        func setStderr(_ data: Data) {
            lock.lock(); stderrData = data; lock.unlock()
        }

        func snapshot() -> (stdout: Data, stderr: Data) {
            lock.lock(); defer { lock.unlock() }
            return (stdoutData, stderrData)
        }
    }

    private static func runKeyscan(arguments: [String], timeout: TimeInterval) throws -> KeyscanResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshKeyscanExecutable)
        process.arguments = arguments
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LC_ALL": "C",
            "LANG": "C",
        ]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            throw SSHError.connectFailed("无法启动 ssh-keyscan：\(error.localizedDescription)")
        }
        let capture = ProcessCapture()
        let ioGroup = DispatchGroup()
        let outHandle = stdoutPipe.fileHandleForReading
        let errHandle = stderrPipe.fileHandleForReading
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = outHandle.readDataToEndOfFile()
            capture.setStdout(data)
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = errHandle.readDataToEndOfFile()
            capture.setStderr(data)
            ioGroup.leave()
        }

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + 0.5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 0.5)
            }
            _ = ioGroup.wait(timeout: .now() + 1.0)
            let partial = capture.snapshot()
            let detail = diagnosticSummary(String(decoding: partial.stderr, as: UTF8.self), fallback: "ssh-keyscan 超时")
            throw SSHError.connectFailed("获取主机密钥超时：\(detail)")
        }
        _ = ioGroup.wait(timeout: .now() + 1.0)
        let data = capture.snapshot()
        return KeyscanResult(
            status: process.terminationStatus,
            stdout: String(decoding: data.stdout, as: UTF8.self),
            stderr: String(decoding: data.stderr, as: UTF8.self)
        )
    }

    /// 解析 ssh-keyscan 输出：仅接受受支持算法、base64 可解码且 blob 内算法名匹配的密钥行；去重并按偏好排序。
    public static func parseHostKeyLines(_ output: String) -> [HostKeyLine] {
        var seen = Set<String>()
        var keys: [HostKeyLine] = []
        for rawLine in output.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 3 else { continue }
            let keyType = parts[1]
            guard allowedHostKeyTypes.contains(keyType) else { continue }
            let base64 = parts[2]
            guard let blob = Data(base64Encoded: base64), !blob.isEmpty, blobMatchesKeyType(blob, keyType: keyType) else {
                continue
            }
            let canonical = blob.base64EncodedString()
            let identity = "\(keyType) \(canonical)"
            guard seen.insert(identity).inserted else { continue }
            let fingerprint = HostKeyFingerprint.fingerprint(blob: blob)
            keys.append(HostKeyLine(keyType: keyType, base64: canonical, blob: blob, fingerprint: fingerprint))
        }
        return keys.sorted { lhs, rhs in
            let lr = hostKeyRank(lhs.keyType)
            let rr = hostKeyRank(rhs.keyType)
            if lr != rr { return lr < rr }
            if lhs.keyType != rhs.keyType { return lhs.keyType < rhs.keyType }
            return lhs.base64 < rhs.base64
        }
    }

    private static func hostKeyRank(_ keyType: String) -> Int {
        switch keyType {
        case "ssh-ed25519": return 0
        case "ecdsa-sha2-nistp256": return 1
        case "ecdsa-sha2-nistp384": return 2
        case "ecdsa-sha2-nistp521": return 3
        case "ssh-rsa": return 4
        default: return 9
        }
    }

    private static func blobMatchesKeyType(_ blob: Data, keyType: String) -> Bool {
        guard blob.count >= 4 else { return false }
        let header = [UInt8](blob.prefix(4))
        let length = (Int(header[0]) << 24) | (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
        guard length > 0, 4 + length <= blob.count else { return false }
        let name = String(decoding: blob.subdata(in: 4..<(4 + length)), as: UTF8.self)
        return name == keyType
    }

    /// known_hosts 首字段：端口 22 用裸主机名/IPv6 字面量，非 22 用 `[host]:port`。
    public static func knownHostsHostPattern(host: String, port: UInt16) -> String {
        var bare = host
        if bare.hasPrefix("["), bare.hasSuffix("]") {
            bare = String(bare.dropFirst().dropLast())
        }
        return port == 22 ? bare : "[\(bare)]:\(port)"
    }

    /// 把已确认的主机密钥写入权限为 0600 的唯一临时文件，返回 URL；调用方负责用 `removeTemporaryKnownHosts` 删除。
    public static func makeTemporaryKnownHosts(hostKeys: [HostKeyLine], host: String, port: UInt16) throws -> URL {
        try makeTemporaryKnownHosts(entries: [(host: host, port: port, keys: hostKeys)])
    }

    /// 为最终目标与所有 ProxyJump 跳板机分别写入严格 known_hosts 条目（0600 唯一临时文件）。
    public static func makeTemporaryKnownHosts(entries: [(host: String, port: UInt16, keys: [HostKeyLine])]) throws -> URL {
        guard !entries.isEmpty else { throw SSHError.connectFailed("缺少主机密钥条目") }
        var lines: [String] = []
        for entry in entries {
            try validateHost(entry.host)
            guard entry.port > 0, !entry.keys.isEmpty else { throw SSHError.connectFailed("主机密钥不完整") }
            let prefix = entry.port == 22 ? entry.host : "[\(entry.host)]:\(entry.port)"
            for line in entry.keys {
                guard allowedHostKeyTypes.contains(line.keyType) else {
                    throw SSHError.connectFailed("不支持的主机密钥类型：\(line.keyType)")
                }
                lines.append("\(prefix) \(line.publicKeyLine)")
            }
        }
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("macxterm-known-hosts-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw SSHError.connectFailed("创建临时 known_hosts 失败")
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let content = lines.joined(separator: "\n") + "\n"
        do {
            try content.write(to: url, atomically: false, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw SSHError.connectFailed("写入临时 known_hosts 失败")
        }
        return url
    }

    /// 供兼容旧调用的私有实现（下面原函数体改名）
    private static func makeTemporaryKnownHostsLegacy(hostKeys: [HostKeyLine], host: String, port: UInt16) throws -> URL {
        try makeTemporaryKnownHosts(entries: [(host: host, port: port, keys: hostKeys)])
    }

    public static func removeTemporaryKnownHosts(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// 系统 ssh 会话所需的一次性主机密钥材料（含 ProxyJump 每一跳）与临时 `-F` 配置。
    public struct SystemSSHHostKeyMaterial: @unchecked Sendable {
        public let entries: [(host: String, port: UInt16, keys: [HostKeyLine])]
        public let knownHostsURL: URL
        public let tempConfigURL: URL?
        public let resolved: SSHResolvedTarget?
        public let confirmation: SystemSSHHostKeyConfirmation?

        public init(entries: [(host: String, port: UInt16, keys: [HostKeyLine])],
                    knownHostsURL: URL,
                    tempConfigURL: URL?,
                    resolved: SSHResolvedTarget?,
                    confirmation: SystemSSHHostKeyConfirmation? = nil) {
            self.entries = entries
            self.knownHostsURL = knownHostsURL
            self.tempConfigURL = tempConfigURL
            self.resolved = resolved
            self.confirmation = confirmation
        }

        public var flatKeys: [HostKeyLine] { entries.flatMap(\.keys) }
    }

    public enum SystemSSHHostKeyHopRole: String, Equatable, Sendable {
        case jump
        case finalTarget
    }

    /// 按跳板机/最终目标分组的单跳主机密钥确认材料。
    public struct SystemSSHHostKeyConfirmationHop: Equatable, Sendable {
        public let role: SystemSSHHostKeyHopRole
        public let order: Int
        public let alias: String?
        public let host: String
        public let port: UInt16
        public let keys: [HostKeyLine]

        public var title: String {
            switch role {
            case .jump: return "跳板机 #\(order)" + (alias.map { "（\($0)）" } ?? "")
            case .finalTarget: return "最终目标" + (alias.map { "（\($0)）" } ?? "")
            }
        }

        public var knownHostsPattern: String {
            SystemSSHSupport.knownHostsHostPattern(host: host, port: port)
        }

        public var displayText: String {
            let address = port == 22 ? host : "\(host):\(port)"
            return (["\(title): \(address)"] + keys.map { "  \($0.keyType) \($0.fingerprint)" })
                .joined(separator: "\n")
        }
    }

    /// 结构化主机密钥确认材料：`hops` 按 ProxyJump 顺序先列跳板机、最后列最终目标。
    public struct SystemSSHHostKeyConfirmation: Equatable, Sendable {
        public let hops: [SystemSSHHostKeyConfirmationHop]
        /// 与旧 `prepareHostKeys(config:confirmation:)` 完全一致的扁平指纹文案。
        public let flatText: String

        public var jumpHops: [SystemSSHHostKeyConfirmationHop] {
            hops.filter { $0.role == .jump }
        }

        public var finalHop: SystemSSHHostKeyConfirmationHop? {
            hops.first { $0.role == .finalTarget }
        }

        /// 按“跳板机 / 最终目标”分组的可读文案。
        public var displayText: String {
            var sections: [String] = []
            let jumps = jumpHops
            if !jumps.isEmpty {
                sections.append("跳板机（\(jumps.count) 跳）:\n" + jumps.map(\.displayText).joined(separator: "\n"))
            }
            if let finalHop {
                sections.append("最终目标:\n" + finalHop.displayText)
            }
            return sections.joined(separator: "\n\n")
        }
    }

    /// 由已扫描的每跳密钥构造分组确认材料；`entries` 顺序与 `targets` 一致（最终目标在前）。
    public static func makeHostKeyConfirmation(
        config: SSHConfig,
        resolved: SSHResolvedTarget?,
        entries: [(host: String, port: UInt16, keys: [HostKeyLine])]
    ) -> SystemSSHHostKeyConfirmation {
        func keys(for host: String, port: UInt16) -> [HostKeyLine] {
            entries.first { $0.host == host && $0.port == port }?.keys ?? []
        }
        let jumps = resolved?.jumpChain ?? []
        var hops: [SystemSSHHostKeyConfirmationHop] = jumps.enumerated().map { index, jump in
            SystemSSHHostKeyConfirmationHop(role: .jump, order: index + 1, alias: jump.alias,
                                            host: jump.host, port: jump.port,
                                            keys: keys(for: jump.host, port: jump.port))
        }
        let finalHost = resolved?.host ?? config.host
        let finalPort = resolved?.port ?? config.port
        hops.append(SystemSSHHostKeyConfirmationHop(role: .finalTarget, order: hops.count + 1,
                                                    alias: config.host, host: finalHost, port: finalPort,
                                                    keys: keys(for: finalHost, port: finalPort)))
        let flatText = entries.flatMap { entry in
            let label = entry.port == 22 ? entry.host : "\(entry.host):\(entry.port)"
            return entry.keys.map { "\(label) \($0.keyType) \($0.fingerprint)" }
        }.joined(separator: "\n")
        return SystemSSHHostKeyConfirmation(hops: hops, flatText: flatText)
    }

    /// 获取最终目标及所有 ProxyJump 跳板机的密钥、执行主机密钥确认、写入 0600 临时 known_hosts 与临时 `-F` 配置。
    /// 仅当显式设置 `MACXTERM_SSH_CONFIG` 时读取白名单配置；默认不触碰用户 ~/.ssh/config。
    public static func prepareHostKeys(config: SSHConfig, confirmation: (String) -> Bool,
                                       keySelection: ((String, UInt16, [HostKeyLine]) throws -> [HostKeyLine])? = nil) async throws -> SystemSSHHostKeyMaterial {
        try await prepareGroupedHostKeys(config: config,
                                         confirmation: { confirmation($0.flatText) },
                                         keySelection: keySelection)
    }

    /// 结构化确认版本：回调可按“跳板机 / 最终目标”分组展示 `confirmation.hops` 与 `confirmation.displayText`。
    public static func prepareGroupedHostKeys(config: SSHConfig,
                                              confirmation: (SystemSSHHostKeyConfirmation) -> Bool,
                                              keySelection: ((String, UInt16, [HostKeyLine]) throws -> [HostKeyLine])? = nil) async throws -> SystemSSHHostKeyMaterial {
        let optIn = try resolvedTargetIfOptedIn(config: config)
        let resolved = optIn?.0
        let targets = resolved?.knownHostsTargets ?? [(config.host, config.port)]
        var entries: [(host: String, port: UInt16, keys: [HostKeyLine])] = []
        for (host, port) in targets {
            let scanned = try await fetchHostKeys(host: host, port: port, timeout: config.timeout)
            let keys = try keySelection?(host, port, scanned) ?? scanned
            guard !keys.isEmpty else { throw SSHError.hostKeyRejected }
            entries.append((host, port, keys))
        }
        let grouped = makeHostKeyConfirmation(config: config, resolved: resolved, entries: entries)
        guard confirmation(grouped) else {
            throw SSHError.hostKeyRejected
        }
        let knownHosts = try makeTemporaryKnownHosts(entries: entries)
        let tempConfig: URL?
        if let resolved {
            do {
                tempConfig = try SSHConfigWhitelist.makeTemporaryConfig(resolved: resolved, knownHostsURL: knownHosts)
            } catch {
                removeTemporaryKnownHosts(knownHosts)
                throw error
            }
        } else {
            tempConfig = nil
        }
        SSHConfigOptInState.shared.recordSystemSSHSession(configPath: optIn?.1.path)
        return SystemSSHHostKeyMaterial(entries: entries, knownHostsURL: knownHosts,
                                        tempConfigURL: tempConfig, resolved: resolved,
                                        confirmation: grouped)
    }

    public static func cleanupHostKeyMaterial(_ material: SystemSSHHostKeyMaterial?) {
        guard let material else { return }
        removeTemporaryKnownHosts(material.knownHostsURL)
        if let config = material.tempConfigURL { SSHConfigWhitelist.removeTemporaryConfig(config) }
    }

    // MARK: - 参数与子进程环境

    public static func makeTerminalArguments(config: SSHConfig, knownHostsURL: URL, plan: SystemSSHAuthPlan) throws -> [String] {
        try makeTerminalArguments(config: config, knownHostsURL: knownHostsURL, plan: plan, resolved: nil, configFileURL: nil)
    }

    /// 使用白名单解析后的目标与临时 `-F` 配置（包含 ProxyJump）；跳板机也受严格主机密钥校验约束。
    public static func makeTerminalArguments(config: SSHConfig, knownHostsURL: URL, plan: SystemSSHAuthPlan,
                                             resolved: SSHResolvedTarget?, configFileURL: URL?) throws -> [String] {
        var args = try commonArguments(config: config, knownHostsURL: knownHostsURL, plan: plan,
                                       verbose: true, resolved: resolved, configFileURL: configFileURL)
        let userIndex = args.firstIndex(of: "-l").map { $0 + 2 } ?? 2
        args.insert(contentsOf: ["-tt", "-v"], at: min(userIndex, args.count))
        args.append(contentsOf: ["--", resolved != nil && configFileURL != nil ? SSHConfigWhitelist.finalHostAlias : (resolved?.host ?? config.host)])
        return args
    }

    /// SFTP 回退可直接使用：`/usr/bin/ssh <options> -s -- <host> sftp`。
    public static func makeSFTPArguments(config: SSHConfig, knownHostsURL: URL, plan: SystemSSHAuthPlan) throws -> [String] {
        try makeSFTPArguments(config: config, knownHostsURL: knownHostsURL, plan: plan, resolved: nil, configFileURL: nil)
    }

    public static func makeSFTPArguments(config: SSHConfig, knownHostsURL: URL, plan: SystemSSHAuthPlan,
                                         resolved: SSHResolvedTarget?, configFileURL: URL?) throws -> [String] {
        var args = try commonArguments(config: config, knownHostsURL: knownHostsURL, plan: plan,
                                       verbose: false, resolved: resolved, configFileURL: configFileURL)
        let destination = resolved != nil && configFileURL != nil ? SSHConfigWhitelist.finalHostAlias : (resolved?.host ?? config.host)
        args.append(contentsOf: ["-s", "--", destination, "sftp"])
        return args
    }

    private static func commonArguments(config: SSHConfig, knownHostsURL: URL, plan: SystemSSHAuthPlan, verbose: Bool,
                                        resolved: SSHResolvedTarget? = nil, configFileURL: URL? = nil) throws -> [String] {
        try validateConfig(config)
        guard knownHostsURL.isFileURL, knownHostsURL.path.hasPrefix("/") else {
            throw SSHError.invalidConfig("临时 known_hosts 路径无效")
        }
        if let configFileURL {
            guard configFileURL.isFileURL, configFileURL.path.hasPrefix("/") else {
                throw SSHError.invalidConfig("临时 ssh_config 路径无效")
            }
        }
        let configFilePath = configFileURL?.path ?? "/dev/null"
        var args: [String] = ["-F", configFilePath, "-p", String(resolved?.port ?? config.port), "-l", resolved?.user ?? config.user]
        if let keyPath = plan.keyPath {
            guard !keyPath.isEmpty, !keyPath.utf8.contains(0) else {
                throw SSHError.invalidConfig("私钥路径无效")
            }
            args.append(contentsOf: ["-i", keyPath, "-o", "IdentitiesOnly=yes"])
        }
        args.append(contentsOf: ["-o", "StrictHostKeyChecking=yes"])
        args.append(contentsOf: ["-o", "UserKnownHostsFile=\(knownHostsURL.path)"])
        args.append(contentsOf: ["-o", "GlobalKnownHostsFile=/dev/null"])
        args.append(contentsOf: ["-o", "UpdateHostKeys=no"])
        args.append(contentsOf: ["-o", "PreferredAuthentications=publickey"])
        args.append(contentsOf: ["-o", "ConnectTimeout=\(keyscanTimeoutSeconds(config.timeout))"])
        if !plan.needsAskpass {
            args.append(contentsOf: ["-o", "BatchMode=yes"])
        }
        if verbose {
            // 仅用于从 stderr 识别 "Authenticated to ..." 认证成功标记；debug 行由 SystemSSHSession 过滤，不进入终端/诊断。
            args.append("-v")
        }
        return args
    }

    /// 构造 ssh 子进程环境：白名单继承基础变量，TERM 来自 config；SSH_AUTH_SOCK 只在 agent 方案保留；不继承 GIT_* 等配置。
    public static func makeLaunchEnvironment(config: SSHConfig, plan: SystemSSHAuthPlan, askpassEnvironment: [String: String] = [:]) -> [String: String] {
        let current = ProcessInfo.processInfo.environment
        var env: [String: String] = [:]
        for key in inheritedEnvironmentKeys {
            if let value = current[key], !value.isEmpty {
                env[key] = value
            }
        }
        if env["PATH"] == nil {
            env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        }
        env["TERM"] = config.terminalType.isEmpty ? "xterm-256color" : config.terminalType
        if case .agent = plan, let socket = current["SSH_AUTH_SOCK"], !socket.isEmpty {
            env["SSH_AUTH_SOCK"] = socket
        }
        for (key, value) in askpassEnvironment {
            env[key] = value
        }
        if askpassEnvironment.isEmpty {
            env.removeValue(forKey: askpassExecutableEnvironmentKey)
            env.removeValue(forKey: askpassRequireEnvironmentKey)
            env.removeValue(forKey: askpassFDEnvironmentKey)
            env.removeValue(forKey: askpassSocketEnvironmentKey)
        }
        return env
    }

    // MARK: - Askpass 传输

    /// main.swift 在 AppKit 初始化前据此决定是否进入 askpass 子模式。
    public static var isAskpassInvocation: Bool {
        let env = ProcessInfo.processInfo.environment
        return env[askpassSocketEnvironmentKey] != nil || env[askpassFDEnvironmentKey] != nil
    }

    private final class SocketFD: @unchecked Sendable {
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        deinit { Darwin.close(fd) }
    }

    private static func makeUnixAddress(path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count <= capacity else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { destination in
            bytes.withUnsafeBytes { source in
                destination.copyMemory(from: source)
            }
        }
        return addr
    }

    /// 一次性 askpass 口令服务端：口令只在进程内存与 AF_UNIX socket 中传输，不落盘。
    /// 随机 0700 目录内创建 0600 socket；只接受同 uid 连接，发送一次口令后立即关闭并删除目录。
    private final class AskpassSocketServer: @unchecked Sendable {
        let environment: [String: String]
        private let passphrase: Data
        private let directoryPath: String
        private let queue = DispatchQueue(label: "macxterm.askpass-server", qos: .userInitiated)
        private let queueKey = DispatchSpecificKey<Void>()
        private var listenBox: SocketFD?
        private var source: DispatchSourceRead?
        private var closed = false

        init(executable: String, passphrase: String) throws {
            guard let passphraseData = passphrase.data(using: .utf8), !passphraseData.isEmpty else {
                throw SSHError.invalidConfig("askpass 口令为空")
            }
            var dirTemplate = Array("/tmp/mx-askpass-XXXXXX".utf8CString)
            let madeDirectory: String? = dirTemplate.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
                return String(cString: base)
            }
            guard let directory = madeDirectory else {
                throw SSHError.connectFailed("无法创建 askpass 临时目录：\(posixErrorMessage())")
            }
            let path = directory + "/s"
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                let code = errno
                try? FileManager.default.removeItem(atPath: directory)
                throw SSHError.connectFailed("无法创建 askpass socket：\(posixErrorMessage(code))")
            }
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, let address = SystemSSHSupport.makeUnixAddress(path: path) else {
                let code = errno
                Darwin.close(fd)
                try? FileManager.default.removeItem(atPath: directory)
                throw SSHError.connectFailed("无法设置 askpass socket：\(posixErrorMessage(code))")
            }
            var addr = address
            let bindResult = withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                let code = errno
                Darwin.close(fd)
                try? FileManager.default.removeItem(atPath: directory)
                throw SSHError.connectFailed("无法绑定 askpass socket：\(posixErrorMessage(code))")
            }
            guard chmod(path, 0o600) == 0 else {
                let code = errno
                Darwin.close(fd)
                try? FileManager.default.removeItem(atPath: directory)
                throw SSHError.connectFailed("无法设置 askpass socket 权限：\(posixErrorMessage(code))")
            }
            guard listen(fd, 1) == 0 else {
                let code = errno
                Darwin.close(fd)
                try? FileManager.default.removeItem(atPath: directory)
                throw SSHError.connectFailed("无法监听 askpass socket：\(posixErrorMessage(code))")
            }
            self.environment = [
                SystemSSHSupport.askpassExecutableEnvironmentKey: executable,
                SystemSSHSupport.askpassRequireEnvironmentKey: "force",
                SystemSSHSupport.askpassSocketEnvironmentKey: path,
            ]
            self.passphrase = passphraseData
            self.directoryPath = directory
            queue.setSpecific(key: queueKey, value: ())
            let box = SocketFD(fd)
            self.listenBox = box
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            reader.setEventHandler { [weak self] in
                self?.acceptLocked()
            }
            reader.setCancelHandler { withExtendedLifetime(box) {} }
            self.source = reader
            reader.resume()
        }

        deinit {
            shutdown()
        }

        private func acceptLocked() {
            guard !closed, let box = listenBox else { return }
            let client = accept(box.fd, nil, nil)
            if client < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { return }
                shutdownLocked()
                return
            }
            var uid: uid_t = 0
            var gid: gid_t = 0
            if getpeereid(client, &uid, &gid) == 0, uid == getuid() {
                _ = SystemSSHSupport.writeAll(fd: client, data: passphrase)
            }
            // 先关闭监听并删除 socket 目录，再关闭客户端连接，保证 askpass 读到 EOF 时目录已清理。
            shutdownLocked()
            Darwin.close(client)
        }

        private func shutdownLocked() {
            guard !closed else { return }
            closed = true
            source?.cancel()
            source = nil
            listenBox = nil
            try? FileManager.default.removeItem(atPath: directoryPath)
        }

        func shutdown() {
            if DispatchQueue.getSpecific(key: queueKey) != nil {
                shutdownLocked()
            } else {
                queue.sync { shutdownLocked() }
            }
        }
    }

    /// 创建 askpass 通道：在 0700 随机目录启动一次性 AF_UNIX 口令服务，并返回 askpass 所需的环境变量增量与 cleanup。
    /// 返回的 env 仅包含 SSH_ASKPASS/SSH_ASKPASS_REQUIRE/MACXTERM_ASKPASS_SOCKET 三项，需合并进 `makeLaunchEnvironment` 的结果。
    /// 口令只存在于进程内存与 socket 传输中；cleanup 可在 ssh 退出后调用（幂等），用于关闭未使用的监听并删除 socket 目录。
    /// 口令为空时返回空 env 与空 cleanup，调用方不应设置任何 askpass 变量。
    public static func askpassLaunchEnvironment(passphrase: String) throws -> (env: [String: String], cleanup: () -> Void) {
        guard !passphrase.isEmpty else {
            return (env: [:], cleanup: {})
        }
        guard let executable = Bundle.main.executablePath, !executable.isEmpty, !executable.utf8.contains(0) else {
            throw SSHError.invalidConfig("无法定位 MacXterm 可执行文件，无法启用 askpass")
        }
        let bytes = Array(passphrase.utf8)
        guard bytes.count <= askpassMaxPassphraseBytes else {
            throw SSHError.invalidConfig("口令过长，无法通过 askpass 传递")
        }
        let server = try AskpassSocketServer(executable: executable, passphrase: passphrase)
        return (env: server.environment, cleanup: { server.shutdown() })
    }

    /// 从 fd 读取全部字节（直到 EOF），供测试与兼容子模式复用；读取失败返回已读到的部分。
    public static func readAskpass(fd: Int32) -> Data {
        guard fd >= 0 else { return Data() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while result.count < askpassReadLimit {
            let remaining = askpassReadLimit - result.count
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, min(raw.count, remaining))
            }
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }

    /// askpass 子进程连接父进程的一次性 AF_UNIX socket，读取全部字节；连接/读取失败返回空 Data。
    public static func readAskpass(socketPath: String) -> Data {
        guard let address = makeUnixAddress(path: socketPath) else { return Data() }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return Data() }
        defer { Darwin.close(fd) }
        var addr = address
        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { return Data() }
        return readAskpass(fd: fd)
    }

    /// askpass 子模式入口：把 fd 中全部字节原样写到 stdout 后退出 0；不初始化 NSApplication，不输出任何其他内容。
    public static func runAskpassAndExit(fd: Int32) -> Never {
        guard fd >= 3 else { Darwin.exit(1) }
        let passphrase = readAskpass(fd: fd)
        if !writeAll(fd: STDOUT_FILENO, data: passphrase) {
            Darwin.exit(1)
        }
        Darwin.exit(0)
    }

    /// main.swift 在 AppKit 初始化前调用；优先走一次性 socket 协议，兼容读取 MACXTERM_ASKPASS_FD。非法/失败静默非零退出。
    public static func runAskpassFromEnvironmentAndExit() -> Never {
        let env = ProcessInfo.processInfo.environment
        let passphrase: Data
        if let socketPath = env[askpassSocketEnvironmentKey], !socketPath.isEmpty {
            passphrase = readAskpass(socketPath: socketPath)
        } else if let raw = env[askpassFDEnvironmentKey], let fd = Int32(raw), fd >= 3 {
            passphrase = readAskpass(fd: fd)
        } else {
            Darwin.exit(1)
        }
        guard !passphrase.isEmpty else { Darwin.exit(1) }
        guard writeAll(fd: STDOUT_FILENO, data: passphrase) else { Darwin.exit(1) }
        Darwin.exit(0)
    }

    fileprivate static func writeAll(fd: Int32, data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 { return false }
                offset += written
            }
            return true
        }
    }

    // MARK: - 退出码与诊断映射

    /// ssh 退出码 0 或远端命令自身的非 255 退出码返回 nil（由 onExit 原样传递退出码）；
    /// 255 按 stderr 诊断映射；被信号终止返回 channelFailed。
    public static func mapSSHExit(exitStatus: Int32?, diagnostics: String) -> SSHError? {
        guard let status = exitStatus else {
            return .channelFailed("SSH 进程被信号终止")
        }
        if status != 255 { return nil }
        let cleaned = stripTerminalControl(diagnostics)
        let lower = cleaned.lowercased()
        let hostKeyPatterns = [
            "host key verification failed",
            "remote host identification has changed",
            "possible dns spoofing detected",
            "host key for ",
            "no matching host key type found",
        ]
        if hostKeyPatterns.contains(where: { lower.contains($0) }) {
            return .hostKeyRejected
        }
        let authPatterns = [
            "permission denied",
            "publickey",
            "passphrase",
            "authentication failed",
            "too many authentication failures",
            "no more authentication methods",
            "authentication agent",
            "ssh_auth_sock",
        ]
        if authPatterns.contains(where: { lower.contains($0) }) {
            return .authenticationFailed(diagnosticSummary(cleaned, fallback: "SSH 认证失败"))
        }
        let connectPatterns = [
            "timed out", "timeout",
            "could not resolve hostname", "could not resolve",
            "name or service not known", "nodename nor servname provided",
            "temporary failure in name resolution",
            "no route to host", "network is unreachable",
            "connection refused", "connection closed", "connection reset",
            "broken pipe", "kex_exchange_identification", "ssh_exchange_identification",
            "banner exchange",
        ]
        if connectPatterns.contains(where: { lower.contains($0) }) {
            return .connectFailed(diagnosticSummary(cleaned, fallback: "SSH 连接失败（退出码 255）"))
        }
        return .connectFailed(diagnosticSummary(cleaned, fallback: "SSH 连接失败（退出码 255）"))
    }

    private static func stripTerminalControl(_ text: String) -> String {
        var result = ""
        var iterator = text.unicodeScalars.makeIterator()
        while let scalar = iterator.next() {
            if scalar.value == 0x1B {
                if let next = iterator.next(), next == "[" {
                    while let c = iterator.next() {
                        if c.value >= 0x40 && c.value <= 0x7E { break }
                    }
                }
                continue
            }
            if scalar.value == 0x0D {
                result.append("\n")
            } else if scalar.value >= 0x20 || scalar == "\n" || scalar == "\t" {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func diagnosticSummary(_ text: String, fallback: String) -> String {
        let cleaned = stripTerminalControl(text)
        let lines = cleaned.split(whereSeparator: { $0 == "\n" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let last = lines.last else { return fallback }
        let collapsed = last.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        if collapsed.count <= 300 { return collapsed }
        return String(collapsed.prefix(300)) + "…"
    }
}
