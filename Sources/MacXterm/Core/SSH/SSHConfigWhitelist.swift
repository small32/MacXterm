import Foundation

/// 白名单解析出的单个 ssh_config 匹配段。仅识别安全、无本地命令执行面的指令：
/// Host / HostName / User / Port / IdentityFile / ProxyJump；其余指令全部忽略。
public struct SSHWhitelistConfig: Equatable, Sendable {
    public var hostName: String?
    public var user: String?
    public var port: UInt16?
    public var identityFile: String?
    public var proxyJump: String?

    public init(hostName: String? = nil, user: String? = nil, port: UInt16? = nil,
                identityFile: String? = nil, proxyJump: String? = nil) {
        self.hostName = hostName
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.proxyJump = proxyJump
    }
}

public struct SSHWhitelistSection: Equatable, Sendable {
    public let patterns: [String]
    public let config: SSHWhitelistConfig
}

/// ProxyJump 跳链中的单跳（已应用白名单段中的别名解析）。
public struct SSHResolvedJumpHop: Equatable, Sendable {
    public let alias: String
    public let user: String?
    public let host: String
    public let port: UInt16
    public let identityFile: String?

    public init(alias: String, user: String? = nil, host: String, port: UInt16, identityFile: String? = nil) {
        self.alias = alias
        self.user = user
        self.host = host
        self.port = port
        self.identityFile = identityFile
    }
}

/// 白名单忽略的指令位置与危险标记；只记录指令名与行号，不输出原始值。
public struct SSHConfigIgnoredDirective: Equatable, Sendable {
    public let line: Int
    public let keyword: String
    public let isDangerous: Bool

    public init(line: Int, keyword: String, isDangerous: Bool) {
        self.line = line
        self.keyword = keyword
        self.isDangerous = isDangerous
    }
}

/// 应用白名单配置后的系统 ssh 连接目标。
public struct SSHResolvedTarget: Equatable, Sendable {
    public let host: String
    public let user: String
    public let port: UInt16
    public let identityFile: String?
    public let proxyJump: String?
    /// 命中原始配置的白名单段，供 ProxyJump 跳板机别名解析与临时 -F 配置复现。
    public let matchingSections: [SSHWhitelistSection]

    public init(host: String, user: String, port: UInt16,
                identityFile: String? = nil, proxyJump: String? = nil,
                matchingSections: [SSHWhitelistSection] = []) {
        self.host = host
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.proxyJump = proxyJump
        self.matchingSections = matchingSections
    }

    /// 解析单个 ProxyJump 条目（user@host:port 或 [ipv6]:port）的原始用户、主机与端口。
    static func parseJumpEntryWithUser(_ raw: String) -> (user: String?, host: String, port: UInt16)? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.lowercased() != "none" else { return nil }
        let components = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        let user = components.count > 1 ? components.dropLast().joined(separator: "@") : nil
        let hostPort = components.last.map(String.init) ?? trimmed
        if hostPort.hasPrefix("["), let close = hostPort.firstIndex(of: "]") {
            let host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<close])
            let rest = hostPort[hostPort.index(after: close)...]
            let port = rest.hasPrefix(":") ? UInt16(rest.dropFirst()) ?? 22 : 22
            return host.isEmpty ? nil : (user, host, port)
        }
        let parts = hostPort.split(separator: ":", omittingEmptySubsequences: false)
        let host = parts.first.map(String.init) ?? hostPort
        let port = parts.count > 1 ? UInt16(parts[1]) ?? 22 : 22
        return host.isEmpty ? nil : (user, host, port)
    }

    /// 解析单个 ProxyJump 条目（user@host:port 或 [ipv6]:port）的原始主机与端口。
    static func parseJumpEntry(_ raw: String) -> (host: String, port: UInt16)? {
        guard let parsed = parseJumpEntryWithUser(raw) else { return nil }
        return (parsed.host, parsed.port)
    }

    /// 应用白名单段中该跳板机别名对应的 HostName / Port（首匹配优先）。
    private func resolvedJump(_ entry: (host: String, port: UInt16)) -> (host: String, port: UInt16) {
        var host = entry.host, port = entry.port
        var resolvedHostName = false, resolvedPort = false
        for section in matchingSections where SSHConfigWhitelist.sectionMatches(section.patterns, host: entry.host) {
            if !resolvedHostName, let name = section.config.hostName { host = name; resolvedHostName = true }
            if !resolvedPort, let p = section.config.port { port = p; resolvedPort = true }
        }
        return (host, port)
    }

    /// 按 ProxyJump 顺序解析的跳板机跳链（别名已按白名单段解析）。
    public var jumpChain: [SSHResolvedJumpHop] {
        guard let proxyJump, proxyJump.lowercased() != "none" else { return [] }
        var result: [SSHResolvedJumpHop] = []
        for raw in proxyJump.split(separator: ",") {
            guard let entry = Self.parseJumpEntryWithUser(String(raw)) else { continue }
            let resolvedHostPort = resolvedJump((entry.host, entry.port))
            var user = entry.user
            var identityFile: String?
            for section in matchingSections where SSHConfigWhitelist.sectionMatches(section.patterns, host: entry.host) {
                if user == nil, let value = section.config.user { user = value }
                if identityFile == nil, let value = section.config.identityFile { identityFile = value }
            }
            result.append(SSHResolvedJumpHop(alias: entry.host, user: user,
                                             host: resolvedHostPort.host, port: resolvedHostPort.port,
                                             identityFile: identityFile))
        }
        return result
    }

    /// 所有应写入临时 known_hosts 的主机/端口（最终目标 + 每一跳，已解析别名并去重）。
    public var knownHostsTargets: [(host: String, port: UInt16)] {
        var result: [(host: String, port: UInt16)] = [(host, port)]
        for hop in jumpChain {
            let item = (hop.host, hop.port)
            guard !result.contains(where: { $0.host == item.0 && $0.port == item.1 }) else { continue }
            result.append(item)
        }
        return result
    }
}

public enum SSHConfigWhitelistError: LocalizedError, Equatable {
    case unsafeValue(String)
    case invalidPort(String)
    case invalidConfig(String)

    public var errorDescription: String? {
        switch self {
        case .unsafeValue(let key): return "ssh_config 白名单拒绝不安全的 \(key) 值"
        case .invalidPort(let value): return "ssh_config 端口无效: \(value)"
        case .invalidConfig(let detail): return "ssh_config 解析失败: \(detail)"
        }
    }
}

public enum SSHConfigWhitelist {
    /// 内部目标别名：避免 ProxyJump 跳板机 ssh 再次匹配最终目标的 Host 段造成自代理递归。
    public static let finalHostAlias = "macxterm-final-target"
    public static let supportedKeywords: Set<String> = ["host", "hostname", "user", "port", "identityfile", "proxyjump"]
    /// 会影响本地命令执行、包含外部文件或主机密钥信任策略的高危指令；预检时单独摘要。
    public static let dangerousIgnoredKeywords: Set<String> = [
        "proxycommand", "localcommand", "permitlocalcommand", "include", "match",
        "userknownhostsfile", "globalknownhostsfile", "stricthostkeychecking", "updatehostkeys",
        "verifyhostkeydns", "hostkeyalias", "forwardagent", "forwardx11", "controlmaster",
        "controlpath", "controlpersist", "localforward", "remoteforward", "dynamicforward",
        "gatewayports", "proxyusefdpass", "command",
    ]
    private static let maxConfigBytes = 512 * 1024

    /// 只读加载显式指定的隔离配置文件；拒绝符号链接、非普通文件与超大文件，不读取任何其他文件。
    public static func readIsolatedConfig(at url: URL) throws -> String {
        guard url.isFileURL, !url.path.isEmpty,
              !url.path.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\u{0}" }) else {
            throw SSHConfigWhitelistError.invalidConfig("配置文件路径无效")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw SSHConfigWhitelistError.invalidConfig("配置文件不存在或不是普通文件")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw SSHConfigWhitelistError.invalidConfig("配置文件必须是普通文件（不接受符号链接）")
        }
        guard let size = attributes[.size] as? NSNumber, size.intValue <= maxConfigBytes else {
            throw SSHConfigWhitelistError.invalidConfig("配置文件超过 \(maxConfigBytes / 1024) KB 上限")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// 汇总被白名单忽略的指令（只保留行号、指令名与危险标记，不保留值）。
    public static func ignoredDirectives(_ text: String) -> [SSHConfigIgnoredDirective] {
        var result: [SSHConfigIgnoredDirective] = []
        for (index, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "="))
            guard let keyword = line.components(separatedBy: separators).first?.lowercased(),
                  !keyword.isEmpty, !supportedKeywords.contains(keyword) else { continue }
            result.append(SSHConfigIgnoredDirective(line: index + 1, keyword: keyword,
                                                    isDangerous: dangerousIgnoredKeywords.contains(keyword)))
        }
        return result
    }

    /// 仅解析白名单指令；未知指令/空行/注释忽略，值有控制字符或 shell 元字符时拒绝。
    public static func parse(_ text: String) throws -> [SSHWhitelistSection] {
        var sections: [SSHWhitelistSection] = []
        var currentPatterns: [String] = []
        var current = SSHWhitelistConfig()
        func flush() {
            if !currentPatterns.isEmpty {
                sections.append(SSHWhitelistSection(patterns: currentPatterns, config: current))
            }
            currentPatterns = []
            current = SSHWhitelistConfig()
        }
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "="))
            let tokens = line.components(separatedBy: separators).filter { !$0.isEmpty }
            guard let keyword = tokens.first?.lowercased() else { continue }
            guard supportedKeywords.contains(keyword) else { continue }
            var value = tokens.dropFirst().joined(separator: " ")
            guard !value.isEmpty else { throw SSHConfigWhitelistError.invalidConfig("\(keyword) 缺少值") }
            if keyword == "proxyjump" {
                // OpenSSH 允许逗号后带空格的多跳写法；规范化后校验，避免空格被误判为命令分隔符。
                value = value.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .joined(separator: ",")
            }
            if keyword != "host" { try validateValue(value, keyword: keyword) }
            switch keyword {
            case "host":
                flush()
                currentPatterns = value.split(whereSeparator: { $0 == " " }).map(String.init).filter { !$0.isEmpty }
                for pattern in currentPatterns { try validateValue(pattern, keyword: keyword, allowNegation: true) }
            case "hostname": current.hostName = value
            case "user": current.user = value
            case "port":
                guard let port = UInt16(value), port > 0 else { throw SSHConfigWhitelistError.invalidPort(value) }
                current.port = port
            case "identityfile": current.identityFile = value
            case "proxyjump": current.proxyJump = value
            default: break
            }
        }
        flush()
        return sections
    }

    /// 应用 ssh_config 的“首次命中优先”语义解析最终目标。
    public static func resolve(host: String, user: String, port: UInt16, configText: String) throws -> SSHResolvedTarget {
        let sections = try parse(configText)
        var resolved = SSHWhitelistConfig()
        for section in sections where sectionMatches(section.patterns, host: host) {
            if resolved.hostName == nil, let v = section.config.hostName { resolved.hostName = v }
            if resolved.user == nil, let v = section.config.user { resolved.user = v }
            if resolved.port == nil, let v = section.config.port { resolved.port = v }
            if resolved.identityFile == nil, let v = section.config.identityFile { resolved.identityFile = v }
            if resolved.proxyJump == nil, let v = section.config.proxyJump { resolved.proxyJump = v }
        }
        // 保留全部解析段，供 ProxyJump 跳板机别名（可能未匹配最终主机）解析与临时 -F 配置复现。
        return SSHResolvedTarget(host: resolved.hostName ?? host,
                                 user: resolved.user ?? user,
                                 port: resolved.port ?? port,
                                 identityFile: resolved.identityFile,
                                 proxyJump: resolved.proxyJump == "none" ? nil : resolved.proxyJump,
                                 matchingSections: sections)
    }

    /// 生成权限 0600 的临时 `-F` 配置：强制所有跳板机与目标使用严格主机密钥校验、临时 known_hosts。
    @discardableResult
    public static func makeTemporaryConfig(resolved: SSHResolvedTarget, knownHostsURL: URL,
                                           directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        guard knownHostsURL.isFileURL, !knownHostsURL.path.contains(where: { $0 == "\n" || $0 == "\r" }) else {
            throw SSHConfigWhitelistError.unsafeValue("UserKnownHostsFile")
        }
        try validateValue(resolved.host, keyword: "HostName")
        try validateValue(resolved.user, keyword: "User")
        if let identity = resolved.identityFile { try validateValue(identity, keyword: "IdentityFile") }
        if let jump = resolved.proxyJump { try validateValue(jump, keyword: "ProxyJump") }
        let dir = directory.appendingPathComponent("MacXtermSSHConfig-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let file = dir.appendingPathComponent("config")
        // 内部目标别名放在最前，保证 OpenSSH 首次命中优先时不会被后续 Host * 覆盖；
        // 后续 Host 段严格保持原始解析顺序，使跳板机别名的 User/Port/IdentityFile 与 resolvedJump 一致。
        var lines: [String] = [
            "Host \(finalHostAlias)",
            "    HostName \(resolved.host)",
            "    User \(resolved.user)",
            "    Port \(resolved.port)",
        ]
        if let identity = resolved.identityFile { lines.append("    IdentityFile \(identity)") }
        if let jump = resolved.proxyJump, jump.lowercased() != "none" { lines.append("    ProxyJump \(jump)") }
        lines += [
            "",
            "Host *",
            "    StrictHostKeyChecking yes",
            "    UserKnownHostsFile \"\(knownHostsURL.path)\"",
            "    GlobalKnownHostsFile /dev/null",
            "    UpdateHostKeys no",
            "    IdentitiesOnly yes",
            // 禁止默认用户身份：未显式配置 IdentityFile 的主机（含跳板）不加载 ~/.ssh/id_* 等默认私钥；
            // 命令行 -i（会话私钥）不受影响，跳板身份只来自其自身 Host 段。
            "    IdentityFile none",
            "    ConnectTimeout 15",
        ]
        for section in resolved.matchingSections {
            let pattern = section.patterns.joined(separator: " ")
            for single in section.patterns { try validateValue(single, keyword: "Host", allowNegation: true) }
            lines.append("")
            lines.append("Host \(pattern)")
            if let hostName = section.config.hostName { lines.append("    HostName \(hostName)") }
            if let user = section.config.user { lines.append("    User \(user)") }
            if let port = section.config.port { lines.append("    Port \(port)") }
            if let identity = section.config.identityFile { lines.append("    IdentityFile \(identity)") }
        }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }

    public static func removeTemporaryConfig(_ url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: dir)
    }

    /// 白名单值校验（隧道配置等内部构造复用同一规则）。
    static func validateValue(_ value: String, keyword: String, allowNegation: Bool = false) throws {
        let body = allowNegation && value.hasPrefix("!") ? String(value.dropFirst()) : value
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "@._-/:+,~[]*?^\\"))
        let scalars = body.unicodeScalars
        for scalar in scalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || !allowed.contains(scalar) {
                throw SSHConfigWhitelistError.unsafeValue(keyword)
            }
        }
        if value.contains("..") || value.contains("$") || value.contains("`") || value.contains("|")
            || value.contains(";") || value.contains("&") || value.contains("\n") || value.contains("\r") {
            throw SSHConfigWhitelistError.unsafeValue(keyword)
        }
    }

    /// 单个模式匹配（`*` 与 `?`）；`!` 前缀表示否定模式。
    static func matches(_ pattern: String, host: String) -> Bool {
        let negated = pattern.hasPrefix("!")
        let body = negated ? String(pattern.dropFirst()) : pattern
        let hit = globMatch(Array(body), Array(host))
        return negated ? !hit : hit
    }

    /// 一个 Host 段匹配当且仅当存在正向模式命中且没有任何否定模式命中（OpenSSH 排除语义）。
    static func sectionMatches(_ patterns: [String], host: String) -> Bool {
        var hasPositive = false
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                if matches(String(pattern.dropFirst()), host: host) { return false }
            } else {
                if matches(pattern, host: host) { hasPositive = true }
            }
        }
        return hasPositive
    }

    private static func globMatch(_ pattern: [Character], _ text: [Character]) -> Bool {
        var dp = Array(repeating: false, count: text.count + 1)
        dp[0] = true
        for ch in pattern {
            var next = Array(repeating: false, count: text.count + 1)
            if ch == "*" {
                next[0] = dp[0]
                for i in 1...text.count { next[i] = dp[i] || next[i - 1] }
            } else {
                for i in 1...text.count {
                    if ch == "?" || ch == text[i - 1] { next[i] = dp[i - 1] }
                }
            }
            dp = next
        }
        return dp[text.count]
    }
}
