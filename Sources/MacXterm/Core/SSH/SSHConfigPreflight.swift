import Foundation

/// 预检报告中的单跳 ProxyJump 信息（已解析别名）。
public struct SSHConfigPreflightHop: Equatable, Sendable {
    public let order: Int
    public let alias: String
    public let user: String?
    public let host: String
    public let port: UInt16
    public let identityFile: String?
    public let knownHostsPattern: String

    public init(order: Int, alias: String, user: String?, host: String, port: UInt16,
                identityFile: String?, knownHostsPattern: String) {
        self.order = order
        self.alias = alias
        self.user = user
        self.host = host
        self.port = port
        self.identityFile = identityFile
        self.knownHostsPattern = knownHostsPattern
    }
}

/// 只读隔离 ssh_config 预检结果；所有字段均来自显式传入的单个配置文件。
public struct SSHConfigPreflightResult: Equatable, Sendable {
    public let configURL: URL
    public let inputHost: String
    public let inputUser: String?
    public let inputPort: UInt16
    public let finalHost: String
    public let finalUser: String?
    public let finalPort: UInt16
    public let identityFile: String?
    public let proxyJump: String?
    public let jumpChain: [SSHConfigPreflightHop]
    public let knownHostsPatterns: [String]
    public let ignoredDirectives: [SSHConfigIgnoredDirective]

    public var dangerousIgnoredDirectives: [SSHConfigIgnoredDirective] {
        ignoredDirectives.filter(\.isDangerous)
    }

    public var reportText: String { SSHConfigPreflight.report(self) }
}

public struct SSHConfigPreflightCLIResult: Equatable, Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
}

/// `MacXterm ssh-config <path> --check` 的纯函数实现，不写任何用户文件、不读取默认 ~/.ssh/config。
public enum SSHConfigPreflight {
    public static let usage = "用法: MacXterm ssh-config <path> --check [--host <alias>] [--user <user>] [--port <port>]"

    /// 只读预检显式指定的隔离配置；host 为 nil 时取首个具体 Host 模式。
    public static func check(configURL: URL, host: String? = nil, user: String? = nil,
                             port: UInt16 = 22) throws -> SSHConfigPreflightResult {
        let text = try SSHConfigWhitelist.readIsolatedConfig(at: configURL)
        let sections = try SSHConfigWhitelist.parse(text)
        let effectiveHost: String
        if let host, !host.isEmpty {
            effectiveHost = host
        } else {
            guard let inferred = sections.flatMap({ $0.patterns })
                .last(where: { !$0.hasPrefix("!") && !$0.contains("*") && !$0.contains("?") }) else {
                throw SSHConfigWhitelistError.invalidConfig("配置文件中没有具体 Host 别名，请通过 --host 指定")
            }
            effectiveHost = inferred
        }
        let resolved = try SSHConfigWhitelist.resolve(host: effectiveHost, user: user ?? "",
                                                      port: port, configText: text)
        let hops = resolved.jumpChain.enumerated().map { index, hop in
            SSHConfigPreflightHop(order: index + 1, alias: hop.alias, user: hop.user,
                                  host: hop.host, port: hop.port, identityFile: hop.identityFile,
                                  knownHostsPattern: SystemSSHSupport.knownHostsHostPattern(host: hop.host, port: hop.port))
        }
        let patterns = resolved.knownHostsTargets.map {
            SystemSSHSupport.knownHostsHostPattern(host: $0.host, port: $0.port)
        }
        return SSHConfigPreflightResult(
            configURL: configURL,
            inputHost: effectiveHost,
            inputUser: user,
            inputPort: port,
            finalHost: resolved.host,
            finalUser: resolved.user.isEmpty ? nil : resolved.user,
            finalPort: resolved.port,
            identityFile: resolved.identityFile,
            proxyJump: resolved.proxyJump,
            jumpChain: hops,
            knownHostsPatterns: patterns,
            ignoredDirectives: SSHConfigWhitelist.ignoredDirectives(text)
        )
    }

    /// 生成中文可读预检报告；不输出被忽略指令的值，避免泄露配置中的敏感参数。
    public static func report(_ result: SSHConfigPreflightResult) -> String {
        var lines: [String] = [
            "隔离 ssh_config 预检（只读，不写入任何文件）",
            "配置文件: \(result.configURL.path)",
            "输入目标: Host=\(result.inputHost) User=\(result.inputUser ?? "(未指定)") Port=\(result.inputPort)",
            "最终目标: Host=\(result.finalHost) User=\(result.finalUser ?? "(未指定)") Port=\(result.finalPort)"
                + (result.identityFile.map { " IdentityFile=\($0)" } ?? ""),
        ]
        if result.jumpChain.isEmpty {
            lines.append("ProxyJump 跳链: 无")
        } else {
            lines.append("ProxyJump 跳链: \(result.jumpChain.count) 跳")
            for hop in result.jumpChain {
                lines.append("  \(hop.order). \(hop.alias) -> \(hop.host):\(hop.port)"
                    + " (User=\(hop.user ?? "(未指定)"), known_hosts=\(hop.knownHostsPattern))"
                    + (hop.identityFile.map { ", IdentityFile=\($0)" } ?? ""))
            }
        }
        lines.append("严格 known_hosts 目标 (\(result.knownHostsPatterns.count) 个，StrictHostKeyChecking=yes):")
        for pattern in result.knownHostsPatterns { lines.append("  - \(pattern)") }
        let dangerous = result.dangerousIgnoredDirectives
        if dangerous.isEmpty {
            lines.append("被白名单忽略的危险指令: 无")
        } else {
            lines.append("被白名单忽略的危险指令 (\(dangerous.count) 条):")
            for item in dangerous { lines.append("  - 第 \(item.line) 行 \(item.keyword)") }
        }
        let other = result.ignoredDirectives.count - dangerous.count
        lines.append("其他非白名单指令（已忽略）: \(other) 条")
        return lines.joined(separator: "\n")
    }

    /// 解析 `MacXterm ssh-config <path> --check ...` 参数并执行预检；argv[0] 为程序名。
    public static func run(arguments: [String]) -> SSHConfigPreflightCLIResult {
        guard arguments.count > 1, arguments[1] == "ssh-config" else {
            return SSHConfigPreflightCLIResult(status: 2, stdout: "", stderr: usage + "\n")
        }
        var path: String?
        var checkFlag = false
        var host: String?
        var user: String?
        var port: UInt16 = 22
        var index = 2
        while index < arguments.count {
            let arg = arguments[index]
            func valueForFlag(_ name: String) -> String? {
                if arg == name {
                    guard index + 1 < arguments.count else { return nil }
                    index += 1
                    return arguments[index]
                }
                if arg.hasPrefix(name + "=") { return String(arg.dropFirst(name.count + 1)) }
                return nil
            }
            if arg == "--check" {
                checkFlag = true
            } else if let value = valueForFlag("--host") {
                host = value
            } else if let value = valueForFlag("--user") {
                user = value
            } else if let rawPort = valueForFlag("--port") {
                guard let parsed = UInt16(rawPort), parsed > 0 else {
                    return SSHConfigPreflightCLIResult(status: 2, stdout: "", stderr: "端口无效: \(rawPort)\n" + usage + "\n")
                }
                port = parsed
            } else if arg.hasPrefix("-") {
                return SSHConfigPreflightCLIResult(status: 2, stdout: "", stderr: "未知参数: \(arg)\n" + usage + "\n")
            } else if path == nil {
                path = arg
            } else {
                return SSHConfigPreflightCLIResult(status: 2, stdout: "", stderr: "多余参数: \(arg)\n" + usage + "\n")
            }
            index += 1
        }
        guard checkFlag, let path, !path.isEmpty else {
            return SSHConfigPreflightCLIResult(status: 2, stdout: "", stderr: usage + "\n")
        }
        do {
            let result = try check(configURL: URL(fileURLWithPath: path), host: host, user: user, port: port)
            return SSHConfigPreflightCLIResult(status: 0, stdout: result.reportText + "\n", stderr: "")
        } catch {
            return SSHConfigPreflightCLIResult(status: 1, stdout: "", stderr: "ssh-config 预检失败: \(error.localizedDescription)\n")
        }
    }
}
