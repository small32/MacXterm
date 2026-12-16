import Foundation

/// 格式 B（Bookmark）编解码：
/// `#<类型码>#<子码>%f1%f2%...#字体#标志#备注#尾`
///
/// 设计原则（与像素级复刻无关，属数据格式研究）：
/// - 已知字段按位置取，未知字段原样保留，不猜语义。
/// - 尾部字体/配色串整体保留，不解析。
/// - decode → encode 必须逐字节相等。
public struct BookmarkRecord: Equatable, Hashable {
    public var typeCode: Int
    public var fields: [String]
    /// 字段之后的所有 `#` 分组（字体、标志、备注、尾），原样保留
    public var tailGroups: [String]

    public init(typeCode: Int, fields: [String], tailGroups: [String]) {
        self.typeCode = typeCode
        self.fields = fields
        self.tailGroups = tailGroups
    }

    /// 协议类型（由类型码映射）。
    public var kind: SessionKind? {
        switch typeCode {
        case 109: return .ssh
        case 91: return .rdp
        case 128: return .vnc
        case 105: return .wsl
        default: return nil
        }
    }

    /// 子码（f[0]）。
    public var subCode: Int { Int(fields.first ?? "") ?? 0 }

    public var host: String? { field(1) }
    public var port: UInt16? { field(2).flatMap(UInt16.init) }
    public var user: String? { field(3) }
    public var secondaryPort: String? { field(9) }
    public var privateKeyPath: String? { field(14) }
    public var proxyType: String? { field(19) }
    public var proxyHost: String? { field(20) }

    public var proxyPort: UInt16? {
        field(21).flatMap(UInt16.init) ?? 1080
    }

    private func field(_ i: Int) -> String? {
        guard i < fields.count else { return nil }
        let v = fields[i]
        return v.isEmpty ? nil : v
    }

    /// 布局标识，例如 `109/27`、`91/32`。
    public var layout: String { "\(typeCode)/\(fields.count)" }

    public static func decode(_ s: String) -> Result<BookmarkRecord, CodecError> {
        guard s.hasPrefix("#") else { return .failure(.invalidPrefix) }
        let parts = s.split(separator: "#", omittingEmptySubsequences: false).map(String.init)
        // parts[0] == ""；parts[1] 类型码；parts[2] 子码；parts[3] 字段串；
        // 其余为尾部组
        guard parts.count >= 4 else { return .failure(.tooFewGroups) }
        guard let code = Int(parts[1]), code > 0 else { return .failure(.badTypeCode) }

        let fieldString = parts[3]
        let fields = fieldString.split(separator: "%", omittingEmptySubsequences: false).map(String.init)
        // 子码单独成组时（parts[2]），把它作为 f[0] 插入
        var allFields = fields
        if allFields.first == nil || allFields[0].isEmpty {
            allFields[0] = parts[2]
        }
        // 有些串中 f[0] 就是子码且与 parts[2] 相同，无需处理

        let tail = Array(parts.dropFirst(4))
        return .success(BookmarkRecord(typeCode: code, fields: allFields, tailGroups: tail))
    }

    public func encode() -> String {
        var out = "#\(typeCode)#"
        out += fields.isEmpty ? "" : fields.joined(separator: "%")
        for g in tailGroups {
            out += "#" + g
        }
        return out
    }

    /// 只覆盖 host/port/user，其余字段与尾部原样保留。
    public mutating func retarget(host: String?, port: UInt16?, user: String?) {
        func set(_ i: Int, _ value: String?) {
            while fields.count <= i { fields.append("") }
            fields[i] = value ?? ""
        }
        if let h = host { set(1, h) }
        if let p = port { set(2, String(p)) }
        if let u = user { set(3, u) }
    }
}

public enum CodecError: Error, Equatable, Hashable {
    case invalidPrefix
    case tooFewGroups
    case badTypeCode
    case noTemplate
    case invalidIni
    case empty
}

/// 各协议的实测骨架（脱敏值），无原始串时据此构造。
/// SSH 27 字段、RDP 32、VNC 15、WSL 仅发行版名。
public enum BookmarkTemplate {
    public static func skeleton(for code: Int) -> String? {
        switch code {
        case 109: // SSH 27 字段
            return "#109#0%10.0.0.1%22%user%%-1%-1%%%%%0%0%0%%%-1%0%0%0%%1080%%0%0%1%#MobaFont%10%0%0%0%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%-1#0# #-1"
        case 91: // RDP 32 字段
            return "#91#4%10.0.0.2%3389%user%0%0%0%0%-1%0%0%-1%%%%%0%0%%-1%%-1%-1%0%-1%0%-1%0%0%0%0%#MobaFont%10%0%0%0%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%0%#0# #-1"
        case 128: // VNC 15 字段
            return "#128#5%10.0.0.3%5900%-1%0%%%%%-1%-1%0%%0%%1080%%%0#MobaFont%10%0%0%0%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%0%#0# #-1"
        case 105: // WSL：仅发行版名
            return "#105#14%Ubuntu-24.04%"
        default:
            return nil
        }
    }

    public static func record(for kind: SessionKind, host: String, port: UInt16, user: String?) -> BookmarkRecord? {
        guard let code = kind.bookmarkTypeCode,
              let skel = skeleton(for: code),
              case .success(var rec) = BookmarkRecord.decode(skel) else { return nil }
        rec.retarget(host: host, port: port, user: user)
        return rec
    }
}

/// 格式 A（SessionsList）：`ssh:user@host|ssh:root@host2|`
public struct SessionsList {
    public struct Entry: Equatable, Hashable {
        public var kind: String
        public var user: String
        public var host: String
        public init(kind: String, user: String, host: String) {
            self.kind = kind; self.user = user; self.host = host
        }
    }

    public var entries: [Entry]

    public init(entries: [Entry]) { self.entries = entries }

    public static func decode(_ s: String) -> SessionsList {
        var result: [Entry] = []
        for chunk in s.split(separator: "|", omittingEmptySubsequences: true) {
            let text = String(chunk)
            guard let colon = text.firstIndex(of: ":") else { continue }
            let kind = String(text[..<colon])
            let rest = String(text[text.index(after: colon)...])
            if let at = rest.firstIndex(of: "@") {
                let user = String(rest[..<at])
                let host = String(rest[rest.index(after: at)...])
                result.append(Entry(kind: kind, user: user, host: host))
            }
        }
        return SessionsList(entries: result)
    }

    public func encode() -> String {
        entries.map { "\($0.kind):\($0.user)@\($0.host)|" }.joined()
    }
}

/// 格式 C（逻辑路径）：`User sessions\Project\Session`
public enum SessionPathCodec {
    public static func decode(_ s: String) -> SessionPath { SessionPath.parse(s) }
    public static func encode(_ p: SessionPath) -> String { p.key }
}
