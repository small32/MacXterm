import AppKit

@MainActor
public final class MXAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let recentTransfersMenu = NSMenu(title: "最近传输")
    private var windowController: MXMainWindowController?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = MXMainWindowController()
        windowController = controller
        controller.showWindow(nil)
        // The bundle .icns gives Finder a valid icon; use the full-bleed Artwork asset for the running Dock/About icon (no system surround).
        if let icon = MXAssets.applicationIcon {
            NSApp.applicationIconImage = icon
        }
        NSApp.activate(ignoringOtherApps: true)
        buildMenu()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func buildMenu() {
        let main = NSMenu()
        let appMenuItem = NSMenuItem()
        main.addItem(appMenuItem)
        let appMenu = NSMenu()
        func entry(_ title: String, _ action: Selector?, _ key: String,
                   _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = action == #selector(NSApplication.terminate(_:)) ? nil : windowController
            if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
            return item
        }
        appMenu.addItem(entry("关于 MacXterm", #selector(MXMainWindowController.showAbout), ""))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(entry("切换深浅色主题", #selector(MXMainWindowController.toggleTheme), "t"))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(entry("退出 MacXterm", #selector(NSApplication.terminate(_:)), "q"))
        appMenuItem.submenu = appMenu

        func addMenu(_ title: String, _ items: [(String, Selector?, String, NSEvent.ModifierFlags)]) {
            let item = NSMenuItem()
            item.title = title
            let menu = NSMenu(title: title)
            for (name, action, key, modifiers) in items {
                menu.addItem(entry(name, action, key, modifiers))
            }
            item.submenu = menu
            main.addItem(item)
        }
        let cmd: NSEvent.ModifierFlags = [.command]

        addMenu("会话", [
            ("新建本地终端", #selector(MXMainWindowController.newTerminalAction), "n", cmd),
            ("导入会话…", #selector(MXMainWindowController.importSessions), "i", cmd),
            ("导出会话…", #selector(MXMainWindowController.exportSessions), "e", cmd),
            ("快速连接", #selector(MXMainWindowController.quickConnect), "k", cmd)
        ])
        addMenu("视图", [
            ("主页", #selector(MXMainWindowController.showHomeAction), "h", cmd),
            ("会话树", #selector(MXMainWindowController.showSessions), "", cmd),
            ("SFTP 面板", #selector(MXMainWindowController.showSFTP), "", cmd),
            ("水平分屏", #selector(MXMainWindowController.splitHorizontally), "d", cmd),
            // AppKit 用 Shift 匹配 key equivalent 时按大写字符比较，写小写 "d" 永远不会命中。
            ("垂直分屏", #selector(MXMainWindowController.splitVertically), "D", [.command, .shift]),
            ("关闭当前标签", #selector(MXMainWindowController.closeCurrentTabAction), "w", cmd),
            ("切换主题", #selector(MXMainWindowController.toggleTheme), "", cmd)
        ])
        addMenu("终端", [
            ("复制", #selector(MXMainWindowController.copyText), "", cmd),
            ("粘贴", #selector(MXMainWindowController.pasteText), "", cmd),
            ("多重执行", #selector(MXMainWindowController.showMultiExecAction), "", cmd),
            ("立即重连 SSH", #selector(MXMainWindowController.retrySSHAction), "", cmd),
            ("停止自动重连", #selector(MXMainWindowController.stopSSHAction), "", cmd)
        ])
        let recentItem = NSMenuItem()
        recentItem.title = "最近传输"
        recentItem.submenu = recentTransfersMenu
        recentTransfersMenu.delegate = self
        let tools = NSMenu(title: "工具")
        tools.addItem(entry("宏录制与回放", #selector(MXMainWindowController.showMacroAction), "m", cmd))
        tools.addItem(entry("SSH 转发", #selector(MXMainWindowController.showForwardingAction), "", cmd))
        tools.addItem(entry("串口终端", #selector(MXMainWindowController.showSerialAction), "", cmd))
        tools.addItem(entry("ZModem 传输", #selector(MXMainWindowController.showZModemAction), "", cmd))
        tools.addItem(NSMenuItem.separator())
        tools.addItem(recentItem)
        let toolsMenuItem = NSMenuItem()
        toolsMenuItem.title = "工具"
        toolsMenuItem.submenu = tools
        main.addItem(toolsMenuItem)
        addMenu("帮助", [
            ("关于 MacXterm", #selector(MXMainWindowController.showAbout), "", cmd)
        ])
        NSApp.mainMenu = main
    }

    public func menuWillOpen(_ menu: NSMenu) {
        guard menu === recentTransfersMenu else { return }
        menu.removeAllItems()
        let records = Array(MXTransferHistory.shared.records.prefix(10))
        if records.isEmpty {
            let empty = NSMenuItem(title: "暂无传输记录", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for record in records {
            let item = NSMenuItem(title: record.menuTitle, action: nil, keyEquivalent: "")
            let sub = NSMenu(title: record.fileName ?? "传输")
            if record.canReveal {
                let reveal = NSMenuItem(title: "在 Finder 中显示", action: #selector(MXMainWindowController.revealRecentTransfer(_:)), keyEquivalent: "")
                reveal.target = windowController
                reveal.representedObject = record.id
                sub.addItem(reveal)
            }
            if record.canRetrySend {
                let retry = NSMenuItem(title: "重试发送", action: #selector(MXMainWindowController.retryRecentTransfer(_:)), keyEquivalent: "")
                retry.target = windowController
                retry.representedObject = record.id
                sub.addItem(retry)
            }
            if record.canRetrySftp {
                let title = record.direction == .sftpUpload ? "重试上传" : "重试下载"
                let retry = NSMenuItem(title: title, action: #selector(MXMainWindowController.retryRecentTransfer(_:)), keyEquivalent: "")
                retry.target = windowController
                retry.representedObject = record.id
                sub.addItem(retry)
            }
            if sub.items.isEmpty {
                let info = NSMenuItem(title: "无可用操作", action: nil, keyEquivalent: "")
                info.isEnabled = false
                sub.addItem(info)
            }
            item.submenu = sub
            menu.addItem(item)
        }
        menu.addItem(NSMenuItem.separator())
        let clear = NSMenuItem(title: "清空记录", action: #selector(clearRecentTransfers), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    @objc private func clearRecentTransfers() {
        MXTransferHistory.shared.clear()
    }
}
