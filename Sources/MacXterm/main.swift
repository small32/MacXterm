import Foundation

/// MacXterm — macOS 原生终端（Swift）。
/// 当前阶段：功能代码优先；界面由用户在 macOS 上补充。
func main() {
    let args = CommandLine.arguments
    let cmd = args.count > 1 ? args[1] : "help"

    switch cmd {
    case "about":
        print("MacXterm — MobaXterm 风格的个人研究用终端（macOS 原生 Swift 实现）")
        print("功能：会话格式解码/导入导出、PTY 终端、SFTP 文件浏览")
    case "decode":
        guard args.count > 2 else {
            print("用法: MacXterm decode <会话串>")
            return
        }
        let value = args[2]
        switch BookmarkRecord.decode(value) {
        case .success(let r):
            print("协议: \(r.kind?.displayName ?? "未知") (类型码 \(r.typeCode))")
            print("布局: \(r.layout)")
            print("主机: \(r.host ?? "-")")
            print("端口: \(r.port.map(String.init) ?? "-")")
            print("用户: \(r.user ?? "-")")
            print("代理端口: \(r.proxyPort.map(String.init) ?? "-")")
            print("字段数: \(r.fields.count)")
            assert(r.encode() == value, "往返自检失败")
        case .failure(let e):
            print("解码失败: \(e)")
        }
    case "import":
        guard args.count > 2 else {
            print("用法: MacXterm import <MobaXterm.ini>")
            return
        }
        var service = SessionService()
        do {
            let n = try service.importINI(path: URL(fileURLWithPath: args[2]))
            try service.store.save(to: storeURL())
            print("已导入 \(n) 个会话到 \(storeURL().path)")
        } catch {
            print("导入失败: \(error)")
        }
    case "export":
        guard args.count > 2 else {
            print("用法: MacXterm export <输出.ini> [--template <模板.ini>]")
            return
        }
        var store: SessionStore
        switch SessionStore.load(from: storeURL()) {
        case .success(let (s, _)): store = s
        case .failure(let e):
            print("读取存储失败: \(e)")
            return
        }
        let service = SessionService(store: store)
        let template: URL? = args.count > 4 && args[3] == "--template"
            ? URL(fileURLWithPath: args[4]) : nil
        do {
            let result = try service.exportINI(template: template)
            try result.data.write(to: URL(fileURLWithPath: args[2]))
            print("已导出 \(result.count) 个会话")
        } catch {
            print("导出失败: \(error)")
        }
    case "list":
        switch SessionStore.load(from: storeURL()) {
        case .success(let (store, warnings)):
            for w in warnings { print("警告: 第 \(w.lineNo) 行 \(w.message)") }
            let sessions = store.list()
            if sessions.isEmpty { print("(无会话)") }
            for s in sessions {
                print("\(s.path.display)\t\(s.kind.displayName)\t\(s.displayAddr)")
            }
        case .failure(let e):
            print("读取失败: \(e)")
        }
    case "recent":
        // MacXterm recent [数量]：按最近使用时间倒序
        let limit = args.count > 2 ? Int(args[2]) : nil
        loadStoreAndSave { store in
            let sessions = store.recent(limit: limit)
            if sessions.isEmpty { print("(无最近使用记录)") }
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            for s in sessions {
                let ts = s.lastUsed.map { fmt.string(from: $0) } ?? "-"
                print("\(ts)\t\(s.path.display)\t\(s.displayAddr)")
            }
        }
    case "touch":
        guard args.count > 2 else {
            print("用法: MacXterm touch <会话路径或名称>")
            return
        }
        var service = SessionService()
        guard case .success(let (loaded, _)) = SessionStore.load(from: storeURL()) else {
            print("读取失败")
            return
        }
        service.store = loaded
        if service.touch(args[2]) {
            do {
                try service.store.save(to: storeURL())
                print("已更新最近使用: \(args[2])")
            } catch { print("保存失败: \(error)") }
        } else {
            print("未找到会话: \(args[2])")
        }
    case "credential":
        handleCredential(args)
    default:
        print("用法: MacXterm <about|decode VALUE|import INI|export OUT [--template INI]|list|recent [N]|touch IDENT|credential set-password|set-passphrase|delete|status IDENT>")
    }
}

/// 读取存储并访问；不做写回（展示类命令用）。
private func loadStoreAndSave(_ body: (SessionStore) -> Void) {
    switch SessionStore.load(from: storeURL()) {
    case .success(let (store, warnings)):
        for w in warnings { print("警告: 第 \(w.lineNo) 行 \(w.message)") }
        body(store)
    case .failure(let e):
        print("读取失败: \(e)")
    }
}

/// 凭据命令：秘密只从标准输入读取（避免出现在进程参数/历史中），不打印秘密值。
private func handleCredential(_ args: [String]) {
    guard args.count > 3 else {
        print("用法: MacXterm credential <set-password|set-passphrase|delete|status> <会话>")
        return
    }
    let action = args[2]
    let ident = args[3]
    var service = SessionService()
    switch SessionStore.load(from: storeURL()) {
    case .success(let (store, _)): service.store = store
    case .failure(let e):
        print("读取存储失败: \(e)")
        return
    }
    let credentials = KeychainCredentialStore()
    do {
        switch action {
        case "set-password":
            let secret = readSecretFromStdin()
            try service.setPassword(secret, forSession: ident, credentials: credentials)
            print("已保存密码到钥匙串: \(ident)")
        case "set-passphrase":
            let secret = readSecretFromStdin()
            try service.setKeyPassphrase(secret, forSession: ident, credentials: credentials)
            print("已保存私钥口令到钥匙串: \(ident)")
        case "delete":
            guard let key = service.store.find(ident: ident) else {
                print("未找到会话: \(ident)")
                return
            }
            if service.store.remove(key: key) {
                try credentials.removeAll(forSession: key)
                try service.store.save(to: storeURL())
                print("已删除会话及其凭据: \(ident)")
            }
        case "status":
            guard let key = service.store.find(ident: ident) else {
                print("未找到会话: \(ident)")
                return
            }
            let hasPwd = try credentials.secret(kind: .password, forSession: key) != nil
            let hasPass = try credentials.secret(kind: .keyPassphrase, forSession: key) != nil
            print("密码: \(hasPwd ? "已保存" : "无")\t私钥口令: \(hasPass ? "已保存" : "无")")
        default:
            print("未知凭据操作: \(action)")
        }
    } catch {
        print("凭据操作失败: \(error)")
    }
}

private func readSecretFromStdin() -> String {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    var s = String(decoding: data, as: UTF8.self)
    while s.hasSuffix("\n") || s.hasSuffix("\r") { s.removeLast() }
    return s
}

private func storeURL() -> URL {
    // 可用 MACXTERM_HOME 指定会话目录（隔离测试）；默认 ~/.macxterm。
    if let override = ProcessInfo.processInfo.environment["MACXTERM_HOME"], !override.isEmpty {
        return URL(fileURLWithPath: override).appendingPathComponent("sessions.tsv")
    }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".macxterm/sessions.tsv")
}

main()
