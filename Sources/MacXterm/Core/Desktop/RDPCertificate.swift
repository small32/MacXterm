import Foundation

/// 一次 RDP 证书探测的结果，供 UI 决定是否弹窗让用户跳过校验。
public struct RDPCertificateInfo: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    /// 证书 Subject CN；无法解析时为 nil。
    public let commonName: String?
    /// openssl 风格指纹：SHA256(DER) 的冒号分隔小写十六进制。
    public let sha256Fingerprint: String
    /// 是否通过系统信任与主机名校验。
    public let trusted: Bool
    /// 不受信时的中文简述；受信时为 nil。
    public let failureReason: String?
}

/// UI 提供的回调：收到不受信证书信息后决定弹窗。
/// 返回 true 表示用户选择跳过本机对该主机+端口的证书校验并记住；false 表示拒绝连接。
public typealias RDPCertificatePrompt = @Sendable (RDPCertificateInfo) async -> Bool

/// 按主机+端口记住的 RDP 证书跳过例外，持久化到 JSON 文件（不保存任何凭据）。
public final class RDPCertificateExceptions: @unchecked Sendable {
    private struct Entry: Codable, Equatable {
        let host: String
        let port: UInt16
        let fingerprint: String
        let skippedAt: Date
    }

    private struct File: Codable {
        var entries: [Entry]
    }

    public let url: URL
    private let lock = NSLock()
    private var entries: [String: Entry]

    /// 默认文件：`$MACXTERM_HOME/rdp-certificate-exceptions.json`（MACXTERM_HOME 非空时），
    /// 否则 `~/.macxterm/rdp-certificate-exceptions.json`。
    public static func defaultURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["MACXTERM_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override).appendingPathComponent("rdp-certificate-exceptions.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".macxterm/rdp-certificate-exceptions.json")
    }

    public init(url: URL? = nil) {
        self.url = url ?? Self.defaultURL()
        self.entries = (try? Self.load(from: self.url)) ?? [:]
    }

    private static func key(host: String, port: UInt16) -> String {
        "\(host.lowercased()):\(port)"
    }

    private static func load(from url: URL) throws -> [String: Entry] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file = try decoder.decode(File.self, from: data)
        var map: [String: Entry] = [:]
        for entry in file.entries { map[key(host: entry.host, port: entry.port)] = entry }
        return map
    }

    private func save(_ entries: [String: Entry]) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let file = File(entries: entries.values.sorted { ($0.host, $0.port) < ($1.host, $1.port) })
        let data = try encoder.encode(file)
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func isSkipped(host: String, port: UInt16) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[Self.key(host: host, port: port)] != nil
    }

    /// 已记住的例外是否仍对应当前服务器证书指纹（大小写与冒号格式规范化）。
    public func matches(host: String, port: UInt16, fingerprint: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[Self.key(host: host, port: port)] else { return false }
        return Self.normalize(entry.fingerprint) == Self.normalize(fingerprint)
    }

    static func normalize(_ fingerprint: String) -> String {
        fingerprint.lowercased().filter { $0 != ":" && !$0.isWhitespace }
    }

    /// 记住跳过：同一主机+端口的指纹被替换为最新值。
    /// 写入前以磁盘内容为准合并，避免多个实例互相覆盖对方的条目。
    public func skip(host: String, port: UInt16, fingerprint: String) throws {
        lock.lock(); defer { lock.unlock() }
        var updated = try Self.load(from: url)
        updated[Self.key(host: host, port: port)] =
            Entry(host: host, port: port, fingerprint: fingerprint, skippedAt: Date())
        try save(updated)
        entries = updated
    }

    /// 清除某主机+端口的例外；文件保留。写入前以磁盘内容为准合并。
    public func reset(host: String, port: UInt16) throws {
        lock.lock(); defer { lock.unlock() }
        entries = try Self.load(from: url)
        entries.removeValue(forKey: Self.key(host: host, port: port))
        try save(entries)
    }
}
