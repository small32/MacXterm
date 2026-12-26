import Foundation

/// 会话协议类型。
public enum SessionKind: String, CaseIterable, Codable, Hashable {
    case ssh
    case rdp
    case vnc
    case wsl
    case telnet
    case localShell
    case ftp
    case sftp
    case serial

    public init?(parse raw: String) {
        switch raw.lowercased() {
        case "ssh": self = .ssh
        case "rdp": self = .rdp
        case "vnc": self = .vnc
        case "wsl": self = .wsl
        case "telnet": self = .telnet
        case "local", "localshell", "shell": self = .localShell
        case "ftp": self = .ftp
        case "sftp": self = .sftp
        case "serial": self = .serial
        default: return nil
        }
    }

    /// 对应 MobaXterm 书签类型码（未知返回 nil）。
    public var bookmarkTypeCode: Int? {
        switch self {
        case .ssh: return 109
        case .rdp: return 91
        case .vnc: return 128
        case .wsl: return 105
        default: return nil
        }
    }

    public var displayName: String {
        switch self {
        case .ssh: return "SSH"
        case .rdp: return "RDP"
        case .vnc: return "VNC"
        case .wsl: return "WSL"
        case .telnet: return "Telnet"
        case .localShell: return "本地终端"
        case .ftp: return "FTP"
        case .sftp: return "SFTP"
        case .serial: return "串口"
        }
    }
}

/// 会话层级路径，例如 `User sessions\Project\Session`。
public struct SessionPath: Codable, Hashable, Comparable {
    public var segments: [String]

    public init(_ segments: [String] = []) {
        self.segments = segments
    }

    public static func parse(_ s: String) -> SessionPath {
        let parts = s.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map { String($0) }
        return SessionPath(parts)
    }

    public var key: String { segments.joined(separator: "\\") }
    public var display: String { key }
    public var name: String { segments.last ?? "" }
    public var isEmpty: Bool { segments.isEmpty }

    public static func < (lhs: SessionPath, rhs: SessionPath) -> Bool {
        lhs.key < rhs.key
    }
}

/// 连接参数：会话如何连接。
public struct ConnectionParams: Codable, Hashable {
    public var host: String
    public var port: UInt16
    public var user: String?

    public init(host: String = "", port: UInt16 = 0, user: String? = nil) {
        self.host = host
        self.port = port
        self.user = user
    }
}

/// 会话：主键为层级路径，而非连接属性。
public struct Session: Codable, Hashable, Identifiable {
    public var path: SessionPath
    public var name: String
    public var kind: SessionKind
    public var conn: ConnectionParams
    public var group: String?
    /// 未知字段的保留区（如 moba.bookmark 原始串、fN 摊平字段）。
    public var options: [String: String]
    /// 最近使用时间（`SessionStore.touch` 更新）；持久化在 TSV 非敏感列中。
    public var lastUsed: Date?
    /// 分组内自定义排序权重（小的在前；默认 0）。
    public var sortOrder: Int

    public var id: String { path.key }

    public init(path: SessionPath, name: String, kind: SessionKind,
                conn: ConnectionParams = ConnectionParams(), group: String? = nil,
                options: [String: String] = [:], lastUsed: Date? = nil, sortOrder: Int = 0) {
        self.path = path
        self.name = name
        self.kind = kind
        self.conn = conn
        self.group = group
        self.options = options
        self.lastUsed = lastUsed
        self.sortOrder = sortOrder
    }

    public init(name: String, kind: SessionKind, host: String, port: UInt16) {
        let p = SessionPath([name])
        self.init(path: p, name: name, kind: kind, conn: ConnectionParams(host: host, port: port))
    }

    /// 原始书签串（导入时保留，导出时按原布局重建）。
    public var rawBookmark: String? { options["moba.bookmark"] }

    /// 地址显示（user@host:port）。
    public var displayAddr: String {
        var s = ""
        if let u = conn.user, !u.isEmpty { s += u + "@" }
        s += conn.host
        if conn.port != 0 { s += ":\(conn.port)" }
        return s
    }
}
