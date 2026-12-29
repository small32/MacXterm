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

    @discardableResult
    mutating func importINI(path: URL, savingTo url: URL, replace: Bool = false) throws -> Int {
        var incoming = SessionService()
        let count = try incoming.importINI(path: path)
        guard count > 0 else { return 0 }
        var added = 0
        store = try SessionStore.update(at: url) { current in
            if replace { current = SessionStore() }
            for (key, session) in incoming.store.sessions where current.sessions[key] == nil {
                current.add(session)
                added += 1
            }
        }
        sourceTemplate = incoming.sourceTemplate
        return added
    }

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
        var keys = Set<String>()
        for s in store.list() {
            guard let rec = bookmark(for: s) else { continue }
            let key = bookmarkKey(s)
            guard keys.insert(key).inserted else {
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteFileExistsError,
                              userInfo: [NSLocalizedDescriptionKey: "多个会话导出为同一书签：\(key)，请先重命名"])
            }
            entries.append((key, rec.encode()))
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

    // MARK: - 最近使用 / 分组 / 排序

    /// 记录一次使用（更新 lastUsed）。返回是否找到该会话。
    @discardableResult
    public mutating func touch(_ ident: String, at date: Date = Date()) -> Bool {
        store.touch(ident, at: date)
    }

    /// 最近使用列表。
    public func recent(limit: Int? = nil) -> [Session] {
        store.recent(limit: limit)
    }

    /// 排序后的会话列表。
    public func sortedSessions(by order: SessionStore.SortOrder = .path) -> [Session] {
        store.sortedSessions(by: order)
    }

    /// 分组视图。
    public func groupedSessions(by innerOrder: SessionStore.SortOrder = .custom) -> [SessionStore.Group] {
        store.grouped(by: innerOrder)
    }

    // MARK: - 凭据（钥匙串）

    /// 私钥路径选项键（非敏感，可随 TSV 保存）。
    public static let privateKeyPathOption = "mx.privateKeyPath"

    /// 会话选项为 "1" 且无密码/私钥时使用 ssh-agent。

    public static let sshAgentOption = "macxterm.ssh.agent"

    /// 为会话设置/更新密码（写入凭据存储，不写 TSV）。
    public func setPassword(_ password: String, forSession ident: String,
                            credentials: CredentialStore) throws {
        guard let key = store.find(ident: ident) else { throw CredentialError.invalidSecret("会话不存在: \(ident)") }
        try credentials.setSecret(password, kind: .password, forSession: key)
    }

    /// 读取会话密码；没有则返回 nil。
    public func password(forSession ident: String, credentials: CredentialStore) throws -> String? {
        guard let key = store.find(ident: ident) else { return nil }
        return try credentials.secret(kind: .password, forSession: key)
    }

    /// 为会话设置/更新私钥口令（写入凭据存储，不写 TSV）。
    public func setKeyPassphrase(_ passphrase: String, forSession ident: String,
                                 credentials: CredentialStore) throws {
        guard let key = store.find(ident: ident) else { throw CredentialError.invalidSecret("会话不存在: \(ident)") }
        try credentials.setSecret(passphrase, kind: .keyPassphrase, forSession: key)
    }

    /// 读取私钥口令；没有则返回 nil。
    public func keyPassphrase(forSession ident: String, credentials: CredentialStore) throws -> String? {
        guard let key = store.find(ident: ident) else { return nil }
        return try credentials.secret(kind: .keyPassphrase, forSession: key)
    }

    /// 指定会话使用某个私钥文件（只保存非敏感路径到 session.options）。
    @discardableResult
    public mutating func setPrivateKeyPath(_ path: String?, forSession ident: String) -> Bool {
        guard let key = store.find(ident: ident), var session = store.sessions[key] else { return false }
        if let path, !path.isEmpty {
            session.options[Self.privateKeyPathOption] = path
        } else {
            session.options.removeValue(forKey: Self.privateKeyPathOption)
        }
        store.sessions[key] = session
        return true
    }

    /// 用会话与凭据构造 SSH 配置（衔接 P1 SSHConnection）。
    /// 优先：已存密码 → 私钥路径 + 钥匙串口令 → 私钥路径（无口令）→ .custom。
    public func sshConfig(forSession ident: String, credentials: CredentialStore,
                          privateKeyPath: String? = nil) throws -> SSHConfig {
        guard let key = store.find(ident: ident), let session = store.sessions[key] else {
            throw SSHError.invalidConfig("会话不存在: \(ident)")
        }
        guard !session.conn.host.isEmpty else { throw SSHError.invalidConfig("会话缺少主机") }
        let user = session.conn.user ?? ""
        guard !user.isEmpty else { throw SSHError.invalidConfig("会话缺少用户名") }
        let port = session.conn.port == 0 ? SSHConfig.defaultPort : session.conn.port

        let auth: SSHAuthMethod
        if let pwd = try credentials.secret(kind: .password, forSession: key) {
            auth = .password(pwd)
        } else if let path = privateKeyPath ?? session.options[Self.privateKeyPathOption], !path.isEmpty {
            let pass = try credentials.secret(kind: .keyPassphrase, forSession: key)
            auth = .privateKey(path: path, passphrase: pass)
        } else if session.options[Self.sshAgentOption] == "1" {
            auth = .sshAgent
        } else {
            auth = .custom
        }
        return SSHConfig(host: session.conn.host, port: port, user: user, authMethod: auth)
    }

    // Remote desktop credentials are keyed by the exact path, never a display-name match.
    public func desktopEndpoint(for path: SessionPath) throws -> DesktopEndpoint {
        guard let session = store.sessions[path.key], let code = session.kind.bookmarkTypeCode,
              session.kind == .rdp || session.kind == .vnc else { throw DesktopError.invalidBookmark }
        let conn = session.conn
        if conn.port == 0, let raw = session.rawBookmark {
            _ = try DesktopEndpoint(bookmark: BookmarkRecord.decode(raw).get())
        }
        let fields = ["", conn.host, conn.port == 0 ? "" : String(conn.port), conn.user ?? ""]
        return try DesktopEndpoint(bookmark: BookmarkRecord(typeCode: code, fields: fields, tailGroups: []))
    }

    public func startRDP(for path: SessionPath, credentials: CredentialStore,
                         executable: URL? = RDPClient.installedClient()) throws -> RDPClient {
        try RDPClient(endpoint: desktopEndpoint(for: path), executable: executable) {
            guard let password = try credentials.secret(kind: .password, forSession: path.key) else {
                throw DesktopError.authenticationRequired
            }
            return password
        }
    }

    /// 异步 RDP 启动：certificatePrompt 非 nil 时先探测证书并按需弹窗；
    /// 例外文件记住的主机+端口直接跳过校验。密码只在证书策略确定后读取。
    public func startRDP(for path: SessionPath, credentials: CredentialStore,
                         executable: URL? = RDPClient.installedClient(),
                         certificatePrompt: RDPCertificatePrompt?,
                         exceptions: RDPCertificateExceptions? = nil) async throws -> RDPClient {
        try await RDPClient(endpoint: desktopEndpoint(for: path), executable: executable,
                            certificatePrompt: certificatePrompt, exceptions: exceptions) {
            guard let password = try credentials.secret(kind: .password, forSession: path.key) else {
                throw DesktopError.authenticationRequired
            }
            return password
        }
    }

    public func secureVNC(for path: SessionPath, credentials: CredentialStore,
                          trustedRootDER: Data? = nil) throws -> VNCClient {
        try VNCClient(endpoint: desktopEndpoint(for: path), trustedRootDER: trustedRootDER) {
            guard let password = try credentials.secret(kind: .password, forSession: path.key) else {
                throw DesktopError.authenticationRequired
            }
            return password
        }
    }

    /// 删除会话及其全部凭据（防止删除后钥匙串残留）。
    @discardableResult
    public mutating func removeSession(_ ident: String, credentials: CredentialStore? = nil) throws -> Bool {
        guard let key = store.find(ident: ident) else { return false }
        if let credentials {
            try credentials.removeAll(forSession: key)
        }
        return store.remove(key: key)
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
