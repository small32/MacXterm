import AppKit
import Foundation

// askpass 子模式：必须在任何 AppKit / NSApplication 初始化之前读取口令并退出。
if SystemSSHSupport.isAskpassInvocation {
    SystemSSHSupport.runAskpassFromEnvironmentAndExit()
}

private var guiDelegate: MXAppDelegate?

@MainActor
func main() {
    if CommandLine.arguments.count == 1 {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        guiDelegate = MXAppDelegate()
        app.delegate = guiDelegate
        app.run()
        return
    }
    let args = CommandLine.arguments
    let cmd = args.count > 1 ? args[1] : "help"

    switch cmd {
    case "about":
        print("MacXterm — MobaXterm 风格的个人研究用终端（macOS 原生 Swift 实现）")
        print("功能：会话格式解码/导入导出、PTY 终端、SFTP 文件浏览")
    case "decode":
        guard args.count == 3 else {
            print("用法: MacXterm decode <会话串>")
            exit(2)
        }
        let value = args[2]
        switch BookmarkRecord.decode(value) {
        case .success(let r):
            guard r.encode() == value else {
                print("解码失败：会话串无法原样还原")
                exit(1)
            }
            print("协议: \(r.kind?.displayName ?? "未知") (类型码 \(r.typeCode))")
            print("布局: \(r.layout)")
            print("主机: \(r.host ?? "-")")
            print("端口: \(r.port.map(String.init) ?? "-")")
            print("用户: \(r.user ?? "-")")
            print("代理端口: \(r.proxyPort.map(String.init) ?? "-")")
            print("字段数: \(r.fields.count)")
        case .failure(let e):
            print("解码失败: \(e)")
            exit(1)
        }
    case "import":
        guard args.count == 3 || (args.count == 4 && args[3] == "--replace") else {
            print("用法: MacXterm import <MobaXterm.ini> [--replace]（默认仅新增，--replace 替换整个会话库）")
            exit(2)
        }
        var service = SessionService()
        do {
            let n = try service.importINI(path: URL(fileURLWithPath: args[2]), savingTo: storeURL(), replace: args.count == 4)
            print("已导入 \(n) 个会话到 \(storeURL().path)")
        } catch {
            print("导入失败: \(error)")
            exit(1)
        }
    case "export":
        guard args.count == 3 || (args.count == 5 && args[3] == "--template") else {
            print("用法: MacXterm export <输出.ini> [--template <模板.ini>]")
            exit(2)
        }
        var store: SessionStore
        switch SessionStore.load(from: storeURL()) {
        case .success(let (s, _)): store = s
        case .failure(let e):
            print("读取存储失败: \(e)")
            exit(1)
        }
        let service = SessionService(store: store)
        let template: URL? = args.count > 4 && args[3] == "--template"
            ? URL(fileURLWithPath: args[4]) : nil
        do {
            let result = try service.exportINI(template: template)
            try result.data.write(to: URL(fileURLWithPath: args[2]), options: .atomic)
            print("已导出 \(result.count) 个会话")
        } catch {
            print("导出失败: \(error.localizedDescription)")
            exit(1)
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
            exit(1)
        }
    case "recent":
        // MacXterm recent [数量]：按最近使用时间倒序
        let limit = args.count > 2 ? Int(args[2]) : nil
        guard args.count == 2 || (args.count == 3 && (limit ?? -1) >= 0) else {
            print("用法: MacXterm recent [非负整数]")
            exit(2)
        }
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
        guard args.count == 3 else {
            print("用法: MacXterm touch <会话路径或名称>")
            exit(2)
        }
        do {
            var touched = false
            try SessionStore.update(at: storeURL()) { touched = $0.touch(args[2]) }
            if touched {
                print("已更新最近使用: \(args[2])")
            } else {
                print("未找到唯一会话，请使用完整路径: \(args[2])")
                exit(1)
            }
        } catch {
            print("保存失败: \(error.localizedDescription)")
            exit(1)
        }
    case "rdp":
        guard args.count == 3 else {
            print("用法: MacXterm rdp <完整会话路径>")
            exit(2)
        }
        // NSAlert 的嵌套事件循环可能提前停止 Swift 异步入口，RDP 命令由 AppKit 驱动到进程结束。
        Task { @MainActor in exit(await runRDP(for: SessionPath.parse(args[2]))) }
        NSApplication.shared.run()
        exit(1)
    case "credential":
        handleCredential(args)
    case "ssh-config":
        let result = SSHConfigPreflight.run(arguments: args)
        if !result.stdout.isEmpty { print(result.stdout, terminator: "") }
        if !result.stderr.isEmpty { FileHandle.standardError.write(Data(result.stderr.utf8)) }
        exit(result.status)
    default:
        print("用法: MacXterm <about|decode VALUE|import INI [--replace]|export OUT [--template INI]|list|recent [N]|touch IDENT|rdp PATH|credential set-password|set-passphrase|delete|status IDENT|ssh-config PATH --check>")
        if !["help", "--help", "-h"].contains(cmd) { exit(2) }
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
        exit(1)
    }
}

/// 凭据命令：秘密只从标准输入读取（避免出现在进程参数/历史中），不打印秘密值。
private func handleCredential(_ args: [String]) {
    guard args.count == 4 else {
        print("用法: MacXterm credential <set-password|set-passphrase|delete|status> <会话>")
        exit(2)
    }
    let action = args[2]
    let ident = args[3]
    var service = SessionService()
    switch SessionStore.load(from: storeURL()) {
    case .success(let (store, _)): service.store = store
    case .failure(let e):
        print("读取存储失败: \(e)")
        exit(1)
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
                exit(1)
            }
            var removed = false
            try SessionStore.update(at: storeURL()) { removed = $0.remove(key: key) }
            if removed {
                try credentials.removeAll(forSession: key)
                print("已删除会话及其凭据: \(ident)")
            } else {
                print("未找到会话: \(ident)")
                exit(1)
            }
        case "status":
            guard let key = service.store.find(ident: ident) else {
                print("未找到会话: \(ident)")
                exit(1)
            }
            let hasPwd = try credentials.secret(kind: .password, forSession: key) != nil
            let hasPass = try credentials.secret(kind: .keyPassphrase, forSession: key) != nil
            print("密码: \(hasPwd ? "已保存" : "无")\t私钥口令: \(hasPass ? "已保存" : "无")")
        default:
            print("未知凭据操作: \(action)")
            exit(1)
        }
    } catch {
        print("凭据操作失败: \(error)")
        exit(1)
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

@MainActor
private func runRDP(for path: SessionPath) async -> Int32 {
    do {
        let (store, _) = try SessionStore.load(from: storeURL()).get()
        let client = try await SessionService(store: store).startRDP(
            for: path, credentials: KeychainCredentialStore(), certificatePrompt: RDPCertificateAlert.prompt)
        let status = await client.waitUntilExit()
        if status != 0 { print("FreeRDP 已退出，状态码：\(status)") }
        return status
    } catch RDPError.certificateRejected {
        print("已取消 RDP 连接。")
    } catch RDPError.missingClient {
        print("未找到 FreeRDP 3 客户端，请先安装 FreeRDP。")
    } catch RDPError.certificateProbeFailed {
        print("无法取得 RDP 服务器证书，请检查地址、端口和 NLA 设置。")
    } catch DesktopError.authenticationRequired {
        print("钥匙串中没有此会话的密码，请先用 credential set-password 保存。")
    } catch DesktopError.invalidBookmark, DesktopError.unsupportedProtocol {
        print("找不到有效的 RDP 会话，请使用 list 中的完整路径。")
    } catch RDPError.invalidUsername {
        print("请先为 RDP 会话填写有效的用户名。")
    } catch {
        print("RDP 连接失败：\(error)")
    }
    return 1
}

MainActor.assumeIsolated { main() }
