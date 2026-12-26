import Foundation

/// 会话业务服务：导入、导出、树构建，供 UI 调用。
public struct SessionService {
    public var store: SessionStore
    /// 最近一次导入的源 INI 原文：无显式模板时以它为模板导出，保留其他节。
    public var sourceTemplate: Data?

    public init(store: SessionStore = SessionStore()) {
        self.store = store
    }

    // MARK: - 导入

    /// 从 MobaXterm.ini 导入 [Bookmarks] 会话，返回新增数量。
    @discardableResult
    public mutating func importINI(path: URL) throws -> Int {
        let data = try Data(contentsOf: path)
        let doc = IniDocument.parse(data: data)
        sourceTemplate = data
        var imported = 0
        for (key, value) in doc.entries(in: "Bookmarks") {
            guard case .success(let rec) = BookmarkRecord.decode(value),
                  let kind = rec.kind else { continue }
            var s = Session(
                path: SessionPath.parse("Bookmarks\\\(key)"),
                name: key,
                kind: kind,
                conn: ConnectionParams(host: rec.host ?? "", port: rec.port ?? 0, user: rec.user)
            )
            // 整条原始串保留：导出时按原布局重建
            s.options["moba.bookmark"] = value
            for (i, f) in rec.fields.enumerated() where !f.isEmpty && f != "-1" {
                s.options["f\(i)"] = f
            }
            if !store.add(s) { imported += 1 }
        }
        return imported
    }

    /// 从 SessionsList（格式 A）导入会话。
    @discardableResult
    public mutating func importSessionsList(_ text: String) -> Int {
        let list = SessionsList.decode(text)
        var added = 0
        for e in list.entries {
            guard let kind = SessionKind(parse: e.kind) else { continue }
            let name = "\(e.user)@\(e.host)"
            let s = Session(name: name, kind: kind, host: e.host, port: 0)
            var copy = s
            copy.conn.user = e.user
            if !store.add(copy) { added += 1 }
        }
        return added
    }

    // MARK: - 导出

    /// 单条会话还原为格式 B 串：优先原始串，否则用模板。
    public func bookmark(for session: Session) -> BookmarkRecord? {
        var rec: BookmarkRecord
        if let raw = session.rawBookmark,
           case .success(let decoded) = BookmarkRecord.decode(raw),
           decoded.kind == session.kind {
            rec = decoded
        } else {
            guard let r = BookmarkTemplate.record(for: session.kind,
                                                   host: session.conn.host,
                                                   port: session.conn.port,
                                                   user: session.conn.user) else { return nil }
            rec = r
        }
        rec.retarget(host: session.conn.host, port: session.conn.port, user: session.conn.user)
        return rec
    }

    /// 书签名（剥掉 Bookmarks\ 前缀）。
    public func bookmarkKey(_ s: Session) -> String {
        let full = s.path.key
        var key: String
        if full.hasPrefix("Bookmarks\\") {
            key = String(full.dropFirst("Bookmarks\\".count))
        } else if full.hasPrefix("Bookmarks/") {
            key = String(full.dropFirst("Bookmarks/".count))
        } else {
            key = full
        }
        return key.isEmpty ? s.name : key
    }

    /// 导出为 INI 字节：显式模板优先；否则用导入源 INI；都没有才新建。
    public func exportINI(template: URL? = nil) throws -> (data: Data, count: Int) {
        var entries: [(key: String, value: String)] = []
        for s in store.list() {
            guard let rec = bookmark(for: s) else { continue }
            entries.append((bookmarkKey(s), rec.encode()))
        }
        guard !entries.isEmpty else { throw CodecError.empty }

        let doc: IniDocument
        if let tpl = template {
            var d = IniDocument.parse(data: try Data(contentsOf: tpl))
            d.replace(section: "Bookmarks", with: entries)
            doc = d
        } else if let src = sourceTemplate {
            var d = IniDocument.parse(data: src)
            d.replace(section: "Bookmarks", with: entries)
            doc = d
        } else {
            var d = IniDocument()
            d.lines.append(.section("[Bookmarks]"))
            d.lines.append(.entry(key: "SubRep", value: ""))
            d.lines.append(.entry(key: "ImgNum", value: String(entries.count)))
            d.lines.append(contentsOf: entries.map { .entry(key: $0.key, value: $0.value) })
            doc = d
        }
        return (Data(doc.encode()), entries.count)
    }

    // MARK: - 会话树

    public struct TreeNode: Equatable, Hashable {
        public var key: String
        public var label: String
        public var level: Int
        public var kind: String
        public var host: String?
        public var port: UInt16?
        public var user: String?
    }

    /// 展开路径为树节点，同名分组去重。
    public func tree() -> [TreeNode] {
        var out: [TreeNode] = []
        var seen = Set<String>()
        for s in store.list() {
            let segs = s.path.segments
            for (i, seg) in segs.enumerated() {
                let key = segs[...i].joined(separator: "\\")
                guard seen.insert(key).inserted else { continue }
                let last = i == segs.count - 1
                out.append(TreeNode(
                    key: key,
                    label: seg,
                    level: i,
                    kind: last ? s.kind.rawValue : (i == 0 ? "group" : "folder"),
                    host: last ? s.conn.host : nil,
                    port: last ? s.conn.port : nil,
                    user: last ? s.conn.user : nil
                ))
            }
        }
        return out
    }
}
