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
            try service.store.save(to: service.store.defaultPath)
            print("已导入 \(n) 个会话到 \(service.store.defaultPath.path)")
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
    default:
        print("用法: MacXterm <about|decode VALUE|import INI|export OUT [--template INI]|list>")
    }
}

private func storeURL() -> URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".macxterm/sessions.tsv")
}

main()
