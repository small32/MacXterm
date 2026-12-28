import Foundation

/// 纯 Swift 会话检测到 opt-in 环境变量时产生的状态栏提示；仅记录环境变量值，不读取该文件。
public struct SSHConfigOptInNotice: Equatable, Sendable {
    public static let environmentKey = "MACXTERM_SSH_CONFIG"
    public let configPath: String
    public let transport: String

    public init(configPath: String, transport: String = "NIOSSH") {
        self.configPath = configPath
        self.transport = transport
    }

    public var message: String {
        "已设置 \(Self.environmentKey)（\(configPath)），但当前连接走纯 Swift \(transport)，不会读取该配置；仅系统 SSH 路径生效。"
    }
}

/// 可查询的 opt-in 配置生效状态，供状态栏显示明确提示。
public enum SSHConfigOptInStatus: Equatable, Sendable {
    case inactive
    case ignoredByPureSwift(SSHConfigOptInNotice)
    case appliedToSystemSSH(configPath: String)

    public var statusBarHint: String? {
        switch self {
        case .inactive:
            return nil
        case .ignoredByPureSwift(let notice):
            return notice.message
        case .appliedToSystemSSH(let path):
            return "已读取 \(SSHConfigOptInNotice.environmentKey)（\(path)）并应用白名单配置"
        }
    }

    /// 仅检查环境变量，不读取其指向的文件、known_hosts 或用户真实配置。
    public static func detectForPureSwift(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> SSHConfigOptInStatus {
        guard let path = environment[SSHConfigOptInNotice.environmentKey], !path.isEmpty else {
            return .inactive
        }
        return .ignoredByPureSwift(SSHConfigOptInNotice(configPath: path))
    }
}

/// 线程安全的状态容器；UI 可直接查询 `SSHConfigOptInState.shared.current.statusBarHint`。
public final class SSHConfigOptInState: @unchecked Sendable {
    public static let shared = SSHConfigOptInState()

    private let lock = NSLock()
    private var currentStatus: SSHConfigOptInStatus = .inactive

    public var current: SSHConfigOptInStatus {
        lock.lock(); defer { lock.unlock() }
        return currentStatus
    }

    public func recordPureSwiftSession(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let status = SSHConfigOptInStatus.detectForPureSwift(environment: environment)
        lock.lock(); currentStatus = status; lock.unlock()
    }

    public func recordSystemSSHSession(configPath: String?) {
        let status: SSHConfigOptInStatus = configPath.map { .appliedToSystemSSH(configPath: $0) } ?? .inactive
        lock.lock(); currentStatus = status; lock.unlock()
    }

    public func clearPureSwiftIfCurrent() {
        lock.lock()
        if case .ignoredByPureSwift = currentStatus { currentStatus = .inactive }
        lock.unlock()
    }

    public func clear() {
        lock.lock(); currentStatus = .inactive; lock.unlock()
    }
}
