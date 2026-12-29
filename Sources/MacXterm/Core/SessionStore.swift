import Darwin
import Foundation

public struct ParseWarning: Equatable, Hashable {
    public var lineNo: Int
    public var message: String
    public init(lineNo: Int, message: String) {
        self.lineNo = lineNo; self.message = message
    }
}

/// 会话存储：TSV 逐行容错，主键为 SessionPath。
public struct SessionStore: Equatable, Hashable {
    public var sessions: [String: Session]

    public init(sessions: [String: Session] = [:]) {
        self.sessions = sessions
    }

    public var defaultPath: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".macxterm/sessions.tsv")
    }

    /// 添加会话；返回 true 表示已存在（调用方据此判断新增）。
    @discardableResult
    public mutating func add(_ session: Session) -> Bool {
        let key = session.path.key
        let existed = sessions[key] != nil
        sessions[key] = session
        return existed
    }

    public func list() -> [Session] {
        sessions.values.sorted { $0.path < $1.path }
    }

    public func find(ident: String) -> String? {
        if sessions[ident] != nil { return ident }
        let matches = sessions.lazy.filter { $0.value.name == ident || $0.value.displayAddr == ident }.prefix(2)
        return matches.count == 1 ? matches.first?.key : nil
    }

    @discardableResult
    public mutating func remove(key: String) -> Bool {
        sessions.removeValue(forKey: key) != nil
    }

    // MARK: - 最近使用 / 排序 / 分组

    /// 记录一次使用：更新 lastUsed（找不到会话返回 false）。
    @discardableResult
    public mutating func touch(_ ident: String, at date: Date = Date()) -> Bool {
        guard let key = find(ident: ident), var session = sessions[key] else { return false }
        session.lastUsed = date
        sessions[key] = session
        return true
    }

    /// 最近使用列表：按 lastUsed 降序（未使用的会话不出现），时间相同按路径升序。
    public func recent(limit: Int? = nil) -> [Session] {
        let used = sessions.values
            .compactMap { s -> (Session, Date)? in s.lastUsed.map { (s, $0) } }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 > b.1 }
                return a.0.path < b.0.path
            }
            .map { $0.0 }
        if let limit, limit >= 0 { return Array(used.prefix(limit)) }
        return used
    }

    /// 会话排序方式。
    public enum SortOrder: String, CaseIterable, Sendable {
        /// 路径字典序（`list()` 的默认行为）
        case path
        /// 显示名（不区分大小写），同名按路径
        case name
        /// 最近使用降序，未使用排最后
        case lastUsed
        /// 分组升序（未分组排最后），组内按 sortOrder 升序再按名称
        case group
        /// 仅自定义权重 sortOrder 升序，再按路径
        case custom
    }

    /// 按指定方式排序返回会话列表。
    public func sortedSessions(by order: SortOrder = .path) -> [Session] {
        let all = Array(sessions.values)
        switch order {
        case .path:
            return all.sorted { $0.path < $1.path }
        case .name:
            return all.sorted {
                let c = $0.name.localizedCaseInsensitiveCompare($1.name)
                if c != .orderedSame { return c == .orderedAscending }
                return $0.path < $1.path
            }
        case .lastUsed:
            return all.sorted { a, b in
                switch (a.lastUsed, b.lastUsed) {
                case let (x?, y?) where x != y: return x > y
                case (nil, .some): return false
                case (.some, nil): return true
                case (.some, .some), (nil, nil):
                    return a.path < b.path
                }
            }
        case .group:
            return all.sorted { a, b in
                switch (a.group, b.group) {
                case (nil, .some): return false
                case (.some, nil): return true
                case let (ga?, gb?) where ga != gb: return ga < gb
                default: break
                }
                if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
                let c = a.name.localizedCaseInsensitiveCompare(b.name)
                if c != .orderedSame { return c == .orderedAscending }
                return a.path < b.path
            }
        case .custom:
            return all.sorted { a, b in
                if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
                return a.path < b.path
            }
        }
    }

    /// 分组视图：命名分组按名称升序，未分组会话放在最后。
    public struct Group: Equatable, Hashable {
        /// 分组名；nil 表示未分组。
        public var name: String?
        public var sessions: [Session]
        /// 用于显示的分组标题。
        public var displayName: String { name ?? "未分组" }
    }

    public func grouped(by innerOrder: SortOrder = .custom) -> [Group] {
        let all = sortedSessions(by: innerOrder)
        var dict: [String?: [Session]] = [:]
        for s in all { dict[s.group, default: []].append(s) }
        var named = dict.filter { $0.key != nil }.sorted { ($0.key ?? "") < ($1.key ?? "") }
        if let ungrouped = dict[nil] {
            named.append((key: nil, value: ungrouped))
        }
        return named.map { Group(name: $0.key, sessions: $0.value) }
    }

    /// 返回指定分组（nil 为未分组）的会话，按组内顺序。
    public func sessions(inGroup group: String?) -> [Session] {
        grouped(by: .custom).first { $0.name == group }?.sessions ?? []
    }

    // MARK: - 转义

    private static func escape(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\t": out += "\\t"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\r\n": out += "\\r\\n"
            case ",": out += "\\c"
            case "=": out += "\\e"
            default: out.append(ch)
            }
        }
        return out
    }

    private static func unescape(_ s: String) -> String {
        var out = ""
        var it = s.makeIterator()
        while let c = it.next() {
            if c == "\\" {
                guard let next = it.next() else { out.append("\\"); break }
                switch next {
                case "t": out.append("\t")
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "c": out.append(",")
                case "e": out.append("=")
                case "-": out.append("-")
                case "\\": out.append("\\")
                default: out.append("\\"); out.append(next)
                }
            } else {
                out.append(c)
            }
        }
        return out
    }

    private static func encodeOptions(_ options: [String: String]) -> String {
        options.keys.sorted().map { k in
            escape(k) + "=" + escape(options[k] ?? "")
        }.joined(separator: ",")
    }

    private static func decodeOptions(_ s: String) -> [String: String] {
        guard !s.isEmpty, s != "-" else { return [:] }
        var out: [String: String] = [:]
        for pair in s.split(separator: ",", omittingEmptySubsequences: false) {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let k = unescape(String(pair[..<eq]))
            let v = unescape(String(pair[pair.index(after: eq)...]))
            out[k] = v
        }
        return out
    }

    // MARK: - 读写

    @discardableResult
    static func update(at url: URL, _ edit: (inout SessionStore) throws -> Void) throws -> SessionStore {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 原子保存会替换 TSV 的 inode，锁必须放在独立的文件上。
        let fd = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let (original, warnings) = try load(from: url).get()
        if let warning = warnings.first {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError, userInfo: [
                NSLocalizedDescriptionKey: "会话库第 \(warning.lineNo) 行\(warning.message)，未覆盖原文件"
            ])
        }
        var updated = original
        try edit(&updated)
        if updated != original { try updated.save(to: url) }
        return updated
    }

    public func save(to url: URL) throws {
        var out = "# MacXterm sessions (research use, unofficial format)\n"
        out += "settings\tbash\tdark\t0\n"
        for s in list() {
            // user/group 列以 "-" 表示 nil；真实值 "-" 转义为 "\-" 避免与哨兵混淆。
            let cols = [
                Self.escape(s.path.key),
                Self.escape(s.name),
                s.kind.rawValue,
                Self.escape(s.conn.host),
                String(s.conn.port),
                s.conn.user.map { $0 == "-" ? "\\-" : Self.escape($0) } ?? "-",
                s.group.map { $0 == "-" ? "\\-" : Self.escape($0) } ?? "-",
                Self.encodeOptions(s.options),
                s.lastUsed.map { String($0.timeIntervalSince1970) } ?? "-",
                String(s.sortOrder)
            ]
            out += cols.joined(separator: "\t") + "\n"
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try out.write(to: url, atomically: true, encoding: .utf8)
    }

    public static func load(from url: URL) -> Result<(SessionStore, [ParseWarning]), Error> {
        let raw: String
        do {
            raw = try String(contentsOf: url, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return .success((SessionStore(), []))
        } catch {
            return .failure(error)
        }
        var store = SessionStore()
        var warnings: [ParseWarning] = []
        let lines = raw.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
        for (idx, rawLine) in lines.enumerated() {
            let lineNo = idx + 1
            let line = rawLine
            if line.isEmpty { continue }
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 6 else {
                if line.hasPrefix("#") || line.hasPrefix("settings\t") { continue }
                warnings.append(ParseWarning(lineNo: lineNo, message: "字段不足 (\(cols.count))"))
                continue
            }
            guard let kind = SessionKind(parse: cols[2]) else {
                warnings.append(ParseWarning(lineNo: lineNo, message: "未知类型 \(cols[2])"))
                continue
            }
            guard let port = UInt16(cols[4]) else {
                warnings.append(ParseWarning(lineNo: lineNo, message: "端口无效 \(cols[4])"))
                continue
            }
            let user = cols[5] == "-" ? nil : unescape(cols[5])
            let group = cols.count > 6 && cols[6] != "-" ? unescape(cols[6]) : nil
            let options = cols.count > 7 ? decodeOptions(cols[7]) : [:]
            // 第 9 列 lastUsed（Unix 秒，可带小数）；第 10 列 sortOrder。旧文件没有这两列。
            var lastUsed: Date? = nil
            if cols.count > 8, cols[8] != "-", let ts = TimeInterval(cols[8]) {
                lastUsed = Date(timeIntervalSince1970: ts)
            }
            let sortOrder = cols.count > 9 ? (Int(cols[9]) ?? 0) : 0
            let path = SessionPath.parse(unescape(cols[0]))
            let name = unescape(cols[1])
            let s = Session(path: path, name: name, kind: kind,
                            conn: ConnectionParams(host: unescape(cols[3]), port: port, user: user),
                            group: group, options: options, lastUsed: lastUsed, sortOrder: sortOrder)
            if store.add(s) {
                warnings.append(ParseWarning(lineNo: lineNo, message: "会话路径重复：\(path.key)"))
            }
        }
        return .success((store, warnings))
    }
}
