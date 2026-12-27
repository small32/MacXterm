import Foundation

/// SSH 认证方式。
public enum SSHAuthMethod: Equatable, Hashable {
    case password(String)
    case privateKey(path: String, passphrase: String?)
    /// 通过 SSH_AUTH_SOCK 上的 ssh-agent 认证。
    case sshAgent
    /// 交给外部回调提供密钥（UI 可接钥匙串）。
    case custom
}

/// SSH 连接配置（与 ConnectionParams 衔接）。
public struct SSHConfig: Equatable, Hashable {
    public var host: String
    public var port: UInt16
    public var user: String
    public var authMethod: SSHAuthMethod
    public var timeout: TimeInterval = 15
    public var terminalType: String = "xterm-256color"

    public init(host: String, port: UInt16 = 22, user: String,
                authMethod: SSHAuthMethod = .custom, timeout: TimeInterval = 15,
                terminalType: String = "xterm-256color") {
        self.host = host
        self.port = port
        self.user = user
        self.authMethod = authMethod
        self.timeout = timeout
        self.terminalType = terminalType
    }

    public static let defaultPort: UInt16 = 22

    public var isComplete: Bool {
        !host.isEmpty && !user.isEmpty && port != 0
    }

    /// 与 ConnectionParams 衔接：从会话连接参数构造 SSH 配置。
    public init?(from conn: ConnectionParams, authMethod: SSHAuthMethod) {
        guard !conn.host.isEmpty else { return nil }
        self.init(host: conn.host,
                  port: conn.port == 0 ? Self.defaultPort : conn.port,
                  user: conn.user ?? "",
                  authMethod: authMethod)
    }
}

/// SSH 错误。
public enum SSHError: Error, LocalizedError, Equatable {
    case invalidConfig(String)
    case connectFailed(String)
    case timeout
    case authenticationFailed(String)
    case hostKeyRejected
    case channelFailed(String)
    case notConnected
    case keyLoadFailed(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfig(let s): return "配置无效: \(s)"
        case .connectFailed(let s): return "连接失败: \(s)"
        case .timeout: return "连接超时"
        case .authenticationFailed(let s): return "认证失败: \(s)"
        case .hostKeyRejected: return "主机密钥被拒绝"
        case .channelFailed(let s): return "通道错误: \(s)"
        case .notConnected: return "未连接"
        case .keyLoadFailed(let s): return "私钥加载失败: \(s)"
        case .unsupported(let s): return "暂不支持: \(s)"
        }
    }
}
