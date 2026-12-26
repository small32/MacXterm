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
        return sessions.first { key, s in
            key == ident || s.name == ident || s.displayAddr == ident
        }?.key
    }

    @discardableResult
    public mutating func remove(key: String) -> Bool {
        sessions.removeValue(forKey: key) != nil
    }

    // MARK: - 转义

    private static func escape(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\t": out += "\\t"
            case "\n": out += "\\n"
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
                case "c": out.append(",")
                case "e": out.append("=")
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

    public func save(to url: URL) throws {
        var out = "# MacXterm sessions (research use, unofficial format)\n"
        out += "settings\tbash\tdark\t0\n"
        for s in list() {
            let cols = [
                Self.escape(s.path.key),
                Self.escape(s.name),
                s.kind.rawValue,
                Self.escape(s.conn.host),
                String(s.conn.port),
                s.conn.user.map(Self.escape) ?? "-",
                s.group.map(Self.escape) ?? "-",
                Self.encodeOptions(s.options)
            ]
            out += cols.joined(separator: "\t") + "\n"
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try out.write(to: url, atomically: true, encoding: .utf8)
    }

    public static func load(from url: URL) -> Result<(SessionStore, [ParseWarning]), Error> {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .success((SessionStore(), []))
        }
        let raw: String
        do {
            raw = try String(contentsOf: url, encoding: .utf8)
        } catch {
            return .failure(error)
        }
        var store = SessionStore()
        var warnings: [ParseWarning] = []
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, rawLine) in lines.enumerated() {
            let lineNo = idx + 1
            let line = rawLine.trimmingCharacters(in: .newlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("settings\t") { continue }
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 6 else {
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
            let path = SessionPath.parse(unescape(cols[0]))
            let name = unescape(cols[1])
            let s = Session(path: path, name: name, kind: kind,
                            conn: ConnectionParams(host: unescape(cols[3]), port: port, user: user),
                            group: group, options: options)
            store.add(s)
        }
        return .success((store, warnings))
    }
}
