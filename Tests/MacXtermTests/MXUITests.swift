import AppKit
import CryptoKit
import Security
import XCTest
@testable import MacXterm

final class MXUITests: XCTestCase {
    override func tearDown() {
        MXTheme.mode = .dark
        super.tearDown()
    }

    // MARK: - Helpers

    private func rgbHex(_ color: NSColor) -> UInt32 {
        let converted = color.usingColorSpace(.sRGB) ?? color
        let r = UInt32(round(converted.redComponent * 255))
        let g = UInt32(round(converted.greenComponent * 255))
        let b = UInt32(round(converted.blueComponent * 255))
        return (r << 16) | (g << 8) | b
    }

    private func mirrorField(_ subject: Any, _ label: String) -> Any? {
        Mirror(reflecting: subject).children.first { $0.label == label }?.value
    }

    private struct TreeRow {
        let title: String
        let level: Int
        let session: Session?
    }

    private func treeRows(in view: MXSessionTreeView) -> [TreeRow] {
        view.visibleRows.map { TreeRow(title: $0.title, level: $0.level, session: $0.session) }
    }

    private func descendants(of view: NSView) -> [NSView] {
        var result: [NSView] = []
        for subview in view.subviews {
            result.append(subview)
            result.append(contentsOf: descendants(of: subview))
        }
        return result
    }

    private func fireAction(of control: NSControl) {
        guard let action = control.action, let target = control.target else { return }
        _ = control.sendAction(action, to: target)
    }

    private func keyEvent(keyCode: UInt16, characters: String = "a") -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
    }

    private func drawOffscreen(_ view: NSView) {
        let image = NSImage(size: NSSize(width: max(1, view.bounds.width), height: max(1, view.bounds.height)))
        image.lockFocus()
        view.draw(view.bounds)
        image.unlockFocus()
    }

    private func fixtureSession(_ name: String, path: [String], host: String = "10.0.0.1", user: String? = "user", port: UInt16 = 22) -> Session {
        Session(path: SessionPath(path), name: name, kind: .ssh,
                conn: ConnectionParams(host: host, port: port, user: user))
    }

    // MARK: - MXTheme / MXMetrics

    func testDarkPaletteMatchesPixelSpec() {
        MXTheme.mode = .dark
        let p = MXTheme.palette
        XCTAssertEqual(rgbHex(p.titlebar), 0x202020)
        XCTAssertEqual(rgbHex(p.panel), 0x141414)
        XCTAssertEqual(rgbHex(p.main), 0x202020)
        XCTAssertEqual(rgbHex(p.terminal), 0x1c1c1c)
        XCTAssertEqual(rgbHex(p.activeTabHome), 0x545454)
        XCTAssertEqual(rgbHex(p.activeTabTerm), 0x1e1e1e)
        XCTAssertEqual(rgbHex(p.border), 0x6a6a6a)
        XCTAssertEqual(rgbHex(p.mainText), 0xd9d9d9)
        XCTAssertEqual(rgbHex(p.titleText), 0xffffff)
        XCTAssertEqual(rgbHex(p.cyan), 0x54ccef)
        XCTAssertEqual(rgbHex(p.green), 0x0eb16c)
        XCTAssertEqual(rgbHex(p.searchBorder), 0xdadada)
        XCTAssertEqual(rgbHex(p.selectionFill), 0x626262)
        XCTAssertEqual(rgbHex(p.selectionBorder), 0x60cdff)
    }

    func testLightPaletteDiffersFromDarkOnChromeAndText() {
        MXTheme.mode = .dark
        let dark = MXTheme.palette
        MXTheme.mode = .light
        let light = MXTheme.palette

        XCTAssertEqual(rgbHex(light.titlebar), 0xf3f3f3)
        XCTAssertEqual(rgbHex(light.panel), 0xffffff)
        XCTAssertEqual(rgbHex(light.main), 0xffffff)
        XCTAssertEqual(rgbHex(light.terminal), 0x1c1c1c)
        XCTAssertEqual(rgbHex(light.activeTabHome), 0xeaeaea)
        XCTAssertEqual(rgbHex(light.mainText), 0x333333)
        XCTAssertEqual(rgbHex(light.searchBorder), 0xb4b4b4)
        XCTAssertEqual(rgbHex(light.cyan), 0x00bbd5)
        XCTAssertEqual(rgbHex(light.selectionFill), 0xd1f5fa)

        XCTAssertNotEqual(rgbHex(dark.titlebar), rgbHex(light.titlebar))
        XCTAssertNotEqual(rgbHex(dark.panel), rgbHex(light.panel))
        XCTAssertNotEqual(rgbHex(dark.mainText), rgbHex(light.mainText))
        XCTAssertNotEqual(rgbHex(dark.activeTabHome), rgbHex(light.activeTabHome))
        XCTAssertEqual(rgbHex(dark.terminal), rgbHex(light.terminal))
    }

    func testMetricsMatchMacOSPixelSpec() {
        XCTAssertEqual(MXMetrics.titlebarReserve, 28)
        XCTAssertEqual(MXMetrics.toolbarIconRow, 32)
        XCTAssertEqual(MXMetrics.toolbarTextRow, 27)
        XCTAssertEqual(MXMetrics.toolbarHeight, 87)
        XCTAssertEqual(MXMetrics.toolbarHeight + MXMetrics.tabStripHeight, 111)
        XCTAssertEqual(MXMetrics.tabStripHeight, 24)
        XCTAssertEqual(MXMetrics.statusBarHeight, 24)
        XCTAssertEqual(MXMetrics.sidebarWidth, 244)
        XCTAssertEqual(MXMetrics.sidebarIconBar, 35)
        XCTAssertEqual(MXMetrics.sidebarDivider, 5)
        XCTAssertEqual(MXMetrics.sidebarIconBar + 204 + MXMetrics.sidebarDivider, MXMetrics.sidebarWidth)
        XCTAssertEqual(MXMetrics.treeRowHeight, 24)
        XCTAssertEqual(MXMetrics.homeButtonHeight, 31)
        XCTAssertEqual(MXMetrics.searchWidth, 403)
        XCTAssertEqual(MXMetrics.searchHeight, 24)
        XCTAssertEqual(MXMetrics.terminalRowHeight, 15)
        XCTAssertEqual(MXMetrics.toolbarIconSpacing, 56)
    }

    // MARK: - MXAssets

    func testEverySpriteLoadsWithExpectedPixelSize() {
        let expected: [String: NSSize] = [
            "star": NSSize(width: 35, height: 43),
            "knife": NSSize(width: 35, height: 39),
            "plane": NSSize(width: 35, height: 38),
            "userfolder": NSSize(width: 22, height: 18),
            "folder": NSSize(width: 22, height: 18),
            "keybox": NSSize(width: 22, height: 18),
            "keybox-sm": NSSize(width: 16, height: 13),
            "circle": NSSize(width: 20, height: 20),
            "hometab": NSSize(width: 57, height: 22),
            "plusbtn": NSSize(width: 34, height: 23)
        ]
        XCTAssertEqual(Set(MXAssets.names), Set(expected.keys))
        for name in MXAssets.names {
            guard let image = MXAssets.image(name) else {
                XCTAssertTrue(false, "missing sprite \(name)")
                continue
            }
            XCTAssertEqual(image.size, expected[name] ?? .zero, "sprite \(name)")
            XCTAssertTrue(image.isValid)
        }
    }

    func testInvalidSpriteNamesReturnNil() {
        XCTAssertNil(MXAssets.image(""))
        XCTAssertNil(MXAssets.image("nonexistent"))
        XCTAssertNil(MXAssets.image("STAR"))
        XCTAssertNil(MXAssets.image("../star"))
        let view = MXAssets.imageView("nonexistent", size: NSSize(width: 22, height: 22))
        XCTAssertNil(view.image)
        XCTAssertEqual(view.imageScaling, .scaleProportionallyDown)
        XCTAssertEqual(view.imageAlignment, .alignCenter)
        XCTAssertEqual(view.frame.size, NSSize(width: 22, height: 22))
        let valid = MXAssets.imageView("star", size: NSSize(width: 22, height: 22))
        XCTAssertNotNil(valid.image)
        XCTAssertEqual(valid.frame.size, NSSize(width: 22, height: 22))
    }

    func testApplicationIconLoadsWithExpectedPixelSize() throws {
        // appicon.png 无 pHYs（72dpi），NSImage 的 point 尺寸与像素尺寸一致。
        let image = try XCTUnwrap(MXAssets.applicationIcon)
        XCTAssertTrue(image.isValid)
        XCTAssertEqual(image.size, NSSize(width: 1024, height: 1024))
    }

    // MARK: - MXSessionTreeView

    func testSessionAndFolderWithSameNameBothRemainAccessible() {
        let tree = MXSessionTreeView(frame: .zero)
        let parent = fixtureSession("Ops", path: ["Ops"])
        let child = fixtureSession("db", path: ["Ops", "db"])
        for sessions in [[parent, child], [child, parent]] {
            tree.reload(sessions: sessions)
            XCTAssertEqual(Set(tree.visibleRows.compactMap { $0.session?.path.key }), Set([parent.path.key, child.path.key]))
            XCTAssertEqual(tree.visibleRows.count, 3)
            tree.reload(sessions: sessions, filter: "db")
            XCTAssertEqual(tree.frame.height, 2 * MXMetrics.treeRowHeight)
        }
    }

    @MainActor
    func testSidebarKeepsLongSessionListScrollableAfterResize() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var store = SessionStore()
        for i in 0..<100 { store.add(fixtureSession("s\(i)", path: ["s\(i)"])) }
        try store.save(to: url)
        let controller = MXMainWindowController(storeURL: url)
        let root = try XCTUnwrap(controller.window?.contentView)
        let tree = try XCTUnwrap(descendants(of: root).compactMap { $0 as? MXSessionTreeView }.first)
        controller.window?.setContentSize(NSSize(width: 900, height: 650))
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(tree.frame.height, 100 * MXMetrics.treeRowHeight)
        controller.reloadSessions(filter: "no-match")
        XCTAssertEqual(tree.frame.height, tree.enclosingScrollView?.contentSize.height ?? 0)
    }

    func testReloadBuildsTreeHierarchyAndSessionLeaves() {
        let tree = MXSessionTreeView(frame: NSRect(x: 0, y: 0, width: 204, height: 24))
        let sessions = [
            fixtureSession("a", path: ["Proj", "a"]),
            fixtureSession("b", path: ["Proj", "sub", "b"], port: 2200),
            fixtureSession("c", path: ["Ops", "c"], port: 3389),
            fixtureSession("Solo", path: ["Solo"])
        ]
        tree.reload(sessions: sessions)
        let rows = treeRows(in: tree)
        XCTAssertEqual(rows.map(\.title), ["Ops", "c", "Proj", "a", "sub", "b", "Solo"])
        XCTAssertEqual(rows.map(\.level), [0, 1, 0, 1, 1, 2, 0])
        XCTAssertEqual(rows.filter { $0.session != nil }.map(\.title), ["c", "a", "b", "Solo"])
        XCTAssertEqual(rows.filter { $0.session == nil }.map(\.title), ["Ops", "Proj", "sub"])
        XCTAssertEqual(tree.frame.size.height, CGFloat(rows.count) * MXMetrics.treeRowHeight)
        drawOffscreen(tree)
    }

    func testReloadFilterMatchesTitleAndAddress() {
        let tree = MXSessionTreeView(frame: NSRect(x: 0, y: 0, width: 204, height: 24))
        let sessions = [
            fixtureSession("Alpha", path: ["Alpha"]),
            fixtureSession("Beta", path: ["Group", "Beta"], port: 2222),
            fixtureSession("Gamma", path: ["Ops", "Gamma"], port: 2200)
        ]
        tree.reload(sessions: sessions, filter: "beta")
        let betaRows = treeRows(in: tree)
        XCTAssertEqual(betaRows.map(\.title), ["Group", "Beta"])
        XCTAssertEqual(betaRows.map(\.level), [0, 1])
        XCTAssertEqual(tree.frame.size.height, 2 * MXMetrics.treeRowHeight)

        tree.reload(sessions: sessions, filter: "ALPHA")
        XCTAssertEqual(treeRows(in: tree).map(\.title), ["Alpha"])

        tree.reload(sessions: sessions, filter: "10.0.0.1")
        XCTAssertEqual(treeRows(in: tree).map(\.title), ["Alpha", "Group", "Beta", "Ops", "Gamma"])

        tree.reload(sessions: sessions, filter: "no-such-session")
        XCTAssertTrue(treeRows(in: tree).isEmpty)
    }

    // MARK: - MXHomeView

    func testReloadShowsAtMostNineRecentSessions() {
        let home = MXHomeView(frame: NSRect(x: 0, y: 0, width: 956, height: 700))
        let names = (0..<12).map { "Session-\($0)" }
        let sessions = names.enumerated().map { index, name in
            fixtureSession(name, path: [name], port: UInt16(2200 + index))
        }
        home.reload(sessions: sessions)

        let buttons = descendants(of: home).compactMap { $0 as? NSButton }
            .filter { names.contains($0.title) }
        XCTAssertEqual(buttons.count, 9)
        XCTAssertEqual(Set(buttons.map(\.title)), Set(names.prefix(9)))
        let first = buttons.first { $0.title == names[0] }
        let last = buttons.first { $0.title == names[8] }
        XCTAssertNotNil(first)
        XCTAssertNotNil(last)
        XCTAssertEqual(first?.frame, NSRect(x: 0, y: 0, width: 187, height: 22))
        XCTAssertEqual(last?.frame, NSRect(x: 374, y: 48, width: 187, height: 22))
        XCTAssertEqual(first?.superview?.frame.size.height, 3 * 24)
        drawOffscreen(home)
    }

    func testSearchAndButtonCallbacksFireViaActions() {
        let home = MXHomeView(frame: NSRect(x: 0, y: 0, width: 956, height: 700))
        var searched: [String] = []
        var newTerminalCount = 0
        var quickConnectCount = 0
        var opened: [Session] = []
        home.onSearch = { searched.append($0) }
        home.onNewTerminal = { newTerminalCount += 1 }
        home.onQuickConnect = { quickConnectCount += 1 }
        home.onOpenSession = { opened.append($0) }

        guard let search = descendants(of: home).compactMap({ $0 as? NSSearchField }).first else {
            XCTAssertTrue(false, "missing search field")
            return
        }
        search.stringValue = "10.0.0.1"
        fireAction(of: search)
        XCTAssertEqual(searched, ["10.0.0.1"])

        let buttons = descendants(of: home).compactMap { $0 as? NSButton }
        guard let newTerminal = buttons.first(where: { $0.title == "新建本地终端" }),
              let quick = buttons.first(where: { $0.title == "快速连接 / 导入会话" }) else {
            XCTAssertTrue(false, "missing home buttons")
            return
        }
        fireAction(of: newTerminal)
        fireAction(of: quick)
        XCTAssertEqual(newTerminalCount, 1)
        XCTAssertEqual(quickConnectCount, 1)

        let session = fixtureSession("Recent", path: ["Recent"])
        home.reload(sessions: [session])
        guard let recentButton = descendants(of: home).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Recent" }) else {
            XCTAssertTrue(false, "missing recent session button")
            return
        }
        fireAction(of: recentButton)
        XCTAssertEqual(opened, [session])
    }

    // MARK: - MXTabStripView

    func testResizingTabStripMakesEveryHiddenTabSelectable() throws {
        let strip = MXTabStripView(frame: NSRect(x: 0, y: 0, width: 1600, height: 24))
        let tabs = (0..<10).map { _ in MXTabStripView.TabItem(id: UUID(), title: "终端", isHome: false) }
        strip.render(tabs: tabs, activeID: tabs.last?.id)
        strip.setFrameSize(NSSize(width: 800, height: 24))
        let overflow = try XCTUnwrap(strip.subviews.compactMap { $0 as? NSPopUpButton }.first)
        XCTAssertFalse(overflow.isHidden)
        let hidden = overflow.itemArray.compactMap { $0.representedObject as? UUID }
        let visible = strip.subviews.compactMap { $0 as? NSButton }.filter { $0.toolTip == "关闭标签" }.map { tabs[$0.tag].id }
        XCTAssertEqual(Set(hidden + visible), Set(tabs.map(\.id)))
        XCTAssertTrue(visible.contains(tabs[9].id))
        var selected: UUID?
        strip.onSelectTab = { selected = $0 }
        overflow.menu?.performActionForItem(at: 1)
        XCTAssertEqual(selected, hidden.first)
        strip.setFrameSize(NSSize(width: 1600, height: 24))
        XCTAssertTrue(overflow.isHidden)
    }

    func testRenderCreatesTabButtons() {
        let strip = MXTabStripView(frame: NSRect(x: 0, y: 0, width: 1200, height: 24))
        let first = UUID()
        let tabs = [
            MXTabStripView.TabItem(id: first, title: "user@10.0.0.1", isHome: false),
            MXTabStripView.TabItem(id: UUID(), title: "Local-1", isHome: false),
            MXTabStripView.TabItem(id: UUID(), title: "Local-2", isHome: false)
        ]
        strip.render(tabs: tabs, activeID: first)
        let buttons = strip.subviews.compactMap { $0 as? NSButton }
        let tabButtons = buttons.filter { $0.toolTip == nil && $0.attributedTitle.string != "×" }
        let closeButtons = buttons.filter { $0.toolTip == "关闭标签" }
        XCTAssertEqual(tabButtons.count, 3)
        XCTAssertEqual(tabButtons.map(\.attributedTitle.string), ["user@10.0.0.1", "Local-1", "Local-2"])
        XCTAssertEqual(closeButtons.count, 3)
        XCTAssertEqual(tabButtons.first?.frame, NSRect(x: 306, y: 1, width: 138, height: 22))
        XCTAssertEqual(closeButtons.first?.frame, NSRect(x: 446, y: 1, width: 20, height: 22))
        XCTAssertEqual(tabButtons[1].frame.origin.x, 470)
        XCTAssertEqual(closeButtons[1].frame.origin.x, 610)
        XCTAssertEqual(tabButtons[2].frame.origin.x, 634)
        XCTAssertEqual(closeButtons[2].frame.origin.x, 774)
        XCTAssertFalse(tabButtons[0].frame.intersects(closeButtons[0].frame))
        drawOffscreen(strip)

        var closed: [UUID] = []
        strip.onCloseTab = { closed.append($0) }
        fireAction(of: closeButtons[1])
        XCTAssertEqual(closed, [tabs[1].id])
        fireAction(of: closeButtons[2])
        XCTAssertEqual(closed, [tabs[1].id, tabs[2].id])
    }

    func testQuickConnectAndStripActionCallbacks() {
        let strip = MXTabStripView(frame: NSRect(x: 0, y: 0, width: 1200, height: 24))
        var quickValues: [String] = []
        var homeCount = 0
        var newTerminalCount = 0
        var selected: [UUID] = []
        strip.onQuickConnect = { quickValues.append($0) }
        strip.onShowHome = { homeCount += 1 }
        strip.onNewTerminal = { newTerminalCount += 1 }
        strip.onSelectTab = { selected.append($0) }

        guard let field = strip.subviews.compactMap({ $0 as? NSTextField }).first else {
            XCTAssertTrue(false, "missing quick field")
            return
        }
        field.stringValue = "   "
        fireAction(of: field)
        XCTAssertTrue(quickValues.isEmpty)

        field.stringValue = "user@10.0.0.1"
        fireAction(of: field)
        XCTAssertEqual(quickValues, ["user@10.0.0.1"])
        XCTAssertEqual(field.stringValue, "")

        let buttons = strip.subviews.compactMap { $0 as? NSButton }
        guard let homeButton = buttons.first(where: { $0.toolTip == "主页" }),
              let plusButton = buttons.first(where: { $0.toolTip == "新建终端" }) else {
            XCTAssertTrue(false, "missing strip buttons")
            return
        }
        fireAction(of: homeButton)
        fireAction(of: plusButton)
        XCTAssertEqual(homeCount, 1)
        XCTAssertEqual(newTerminalCount, 1)

        let id = UUID()
        strip.render(tabs: [MXTabStripView.TabItem(id: id, title: "user@10.0.0.1", isHome: false)], activeID: id)
        guard let tabButton = strip.subviews.compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "user@10.0.0.1" }) else {
            XCTAssertTrue(false, "missing tab button")
            return
        }
        fireAction(of: tabButton)
        XCTAssertEqual(selected, [id])
    }

    // MARK: - MXTerminalView

    func testFeedUpdatesScreenAndParsesANSI() {
        let view = MXTerminalView(paneID: UUID())
        view.feed(Data("hello user@10.0.0.1\r\nsecond line".utf8))
        XCTAssertTrue(view.screen.plainText.contains("hello user@10.0.0.1"))
        XCTAssertTrue(view.screen.plainText.contains("second line"))

        let styled = MXTerminalView(paneID: UUID())
        styled.feed(Data("\u{1B}[1;31mRED\u{1B}[0m".utf8))
        XCTAssertEqual(styled.screen.lines[0][0].ch, "R")
        XCTAssertEqual(styled.screen.lines[0][0].fg, 9)
        XCTAssertTrue(styled.screen.lines[0][0].bold)
        XCTAssertFalse(styled.screen.lines[0][3].bold)
        drawOffscreen(styled)
    }

    func testKeyDownControlSequenceMapping() {
        let view = MXTerminalView(paneID: UUID())
        var outputs: [String] = []
        view.onInput = { outputs.append(String(decoding: $0, as: UTF8.self)) }
        let cases: [(UInt16, String)] = [
            (36, "\r"), (48, "\t"), (51, "\u{7f}"), (53, "\u{1b}"),
            (123, "\u{1b}[D"), (124, "\u{1b}[C"), (125, "\u{1b}[B"), (126, "\u{1b}[A"),
            (115, "\u{1b}[H"), (119, "\u{1b}[F"), (116, "\u{1b}[5~"), (121, "\u{1b}[6~"),
            (0, "a")
        ]
        for (code, _) in cases {
            guard let event = keyEvent(keyCode: code) else {
                XCTAssertTrue(false, "failed to create key event \(code)")
                continue
            }
            view.keyDown(with: event)
        }
        XCTAssertEqual(outputs, cases.map(\.1))
    }

    func testLayoutUpdatesColsRowsAndResizeCallback() {
        let view = MXTerminalView(paneID: UUID())
        var resizes: [(UInt16, UInt16)] = []
        view.onResize = { resizes.append(($0, $1)) }
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        view.layout()

        let charWidth = ("M" as NSString).size(withAttributes: [.font: MXTheme.terminalFont]).width
        let expectedCols = max(20, Int(800 / max(charWidth, 1)))
        let expectedRows = max(5, Int(300 / MXMetrics.terminalRowHeight))
        XCTAssertEqual(view.screen.cols, expectedCols)
        XCTAssertEqual(view.screen.rows, expectedRows)
        XCTAssertEqual(resizes.count, 1)
        XCTAssertEqual(resizes.first?.0, UInt16(expectedCols))
        XCTAssertEqual(resizes.first?.1, UInt16(expectedRows))

        view.layout()
        XCTAssertEqual(resizes.count, 1)

        view.frame = NSRect(x: 0, y: 0, width: 10, height: 10)
        view.layout()
        XCTAssertTrue(view.screen.cols >= 20)
        XCTAssertTrue(view.screen.rows >= 5)
        XCTAssertEqual(resizes.count, 2)
    }

    // MARK: - MXTerminalSplitView

    func testHorizontalSplitCreatesTwoPanesWithExpectedFrames() {
        let split = MXTerminalSplitView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let leftID = UUID()
        let rightID = UUID()
        split.render(layout: .split(.horizontal, .pane(leftID), .pane(rightID)))

        let panes = split.subviews.compactMap { $0 as? MXTerminalView }
        XCTAssertEqual(panes.count, 2)
        XCTAssertEqual(Set(panes.map(\.paneID)), Set([leftID, rightID]))
        XCTAssertEqual(panes.first { $0.paneID == leftID }?.frame,
                       NSRect(x: 0, y: 0, width: 400, height: 600))
        XCTAssertEqual(panes.first { $0.paneID == rightID }?.frame,
                       NSRect(x: 401, y: 0, width: 399, height: 600))

        split.feed(paneID: leftID, data: Data("left-only".utf8))
        XCTAssertTrue(panes.first { $0.paneID == leftID }?.screen.plainText.contains("left-only") ?? false)
        XCTAssertFalse(panes.first { $0.paneID == rightID }?.screen.plainText.contains("left-only") ?? true)
        drawOffscreen(split)
    }

    func testVerticalSplitFramesAndPruningRemovedPanes() {
        let split = MXTerminalSplitView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let topID = UUID()
        let bottomID = UUID()
        split.render(layout: .split(.vertical, .pane(topID), .pane(bottomID)))
        let panes = split.subviews.compactMap { $0 as? MXTerminalView }
        XCTAssertEqual(panes.count, 2)
        XCTAssertEqual(panes.first { $0.paneID == topID }?.frame,
                       NSRect(x: 0, y: 0, width: 800, height: 300))
        XCTAssertEqual(panes.first { $0.paneID == bottomID }?.frame,
                       NSRect(x: 0, y: 301, width: 800, height: 299))

        split.render(layout: .pane(topID))
        let remaining = split.subviews.compactMap { $0 as? MXTerminalView }
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.paneID, topID)
        XCTAssertEqual(remaining.first?.frame, NSRect(x: 0, y: 0, width: 800, height: 600))
    }

    func testSplitInputCallbackForwardsPaneID() {
        let split = MXTerminalSplitView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let paneID = UUID()
        split.render(layout: .pane(paneID))
        var received: [(UUID, String)] = []
        split.onInput = { received.append(($0, String(decoding: $1, as: UTF8.self))) }
        guard let pane = split.subviews.compactMap({ $0 as? MXTerminalView }).first,
              let event = keyEvent(keyCode: 36) else {
            XCTAssertTrue(false, "missing pane or key event")
            return
        }
        pane.keyDown(with: event)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.0, paneID)
        XCTAssertEqual(received.first?.1, "\r")
    }

    // MARK: - MXStatusBarView

    func testReplacingStatusInvalidatesPreviousPaneAction() {
        let bar = MXStatusBarView(frame: NSRect(x: 0, y: 0, width: 600, height: MXMetrics.statusBarHeight))
        bar.statusText = "A"
        bar.actionTitle = "重试发送"
        bar.onAction = { XCTFail("不应执行旧窗格操作") }
        drawOffscreen(bar)
        bar.statusText = "B"
        XCTAssertNil(bar.actionTitle)
        XCTAssertNil(bar.onAction)
        XCTAssertTrue(bar.actionRect.isEmpty)
    }

    func testStatusBarActionIsClickableAndDoesNotOverlapTerminal() {
        let bar = MXStatusBarView(frame: NSRect(x: 0, y: 0, width: 600, height: MXMetrics.statusBarHeight))
        bar.statusText = "ZModem 接收完成：file.bin"
        bar.detailText = "120×32 · 0 个会话 · 深色"
        bar.actionTitle = "在 Finder 中显示"
        var clicked = 0
        bar.onAction = { clicked += 1 }
        drawOffscreen(bar)
        // 动作按钮在状态栏右侧（detailText 左移后仍保留）；扫描右侧区域找到可命中点。
        var hitPoint: NSPoint?
        for x in stride(from: bar.bounds.maxX - 16, through: bar.bounds.midX, by: -4) {
            let probe = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: x, y: 12),
                                           modifierFlags: [], timestamp: 0, windowNumber: 0,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            let before = clicked
            bar.mouseDown(with: probe)
            if clicked > before { hitPoint = NSPoint(x: x, y: 12); break }
        }
        XCTAssertNotNil(hitPoint, "状态栏右侧动作文字应可点击")
        XCTAssertEqual(clicked, 1)
        bar.actionTitle = nil
        // 即使尚未重绘，旧动作命中区也必须立即失效。
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: hitPoint ?? NSPoint(x: 580, y: 12),
                                       modifierFlags: [], timestamp: 0, windowNumber: 0,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        bar.mouseDown(with: event)
        XCTAssertEqual(clicked, 1, "无动作时不触发，即使尚未重绘")
        drawOffscreen(bar)
        bar.mouseDown(with: event)
        XCTAssertEqual(clicked, 1, "重绘后旧命中区不得残留")
    }

    func testStatusBarTruncatesLongStatusAndDetailInNarrowWindow() {
        let longStatus = "ZModem 串口接收完成：" + String(repeating: "很长的文件名", count: 20)
        let longDetail = "120×32 · /very/long/path/" + String(repeating: "segment/", count: 20) + "final-file.bin"
        for width in [CGFloat(220), 320, 600] {
            for mode in [MXThemeMode.dark, .light] {
                MXTheme.mode = mode
                let bar = MXStatusBarView(frame: NSRect(x: 0, y: 0, width: width, height: MXMetrics.statusBarHeight))
                bar.statusText = longStatus
                bar.detailText = longDetail
                bar.actionTitle = "在 Finder 中显示"
                bar.applyTheme()
                drawOffscreen(bar)
                XCTAssertGreaterThan(bar.actionRect.width, 0)
                XCTAssertLessThanOrEqual(bar.actionRect.maxX, width - 4, "动作按钮必须留在状态栏内")
                XCTAssertGreaterThanOrEqual(bar.actionRect.minX, 8)
            }
        }
        MXTheme.mode = .dark
    }

    func testTransferHistoryKeepsNewestAndExposesRevealRetry() {
        let history = MXTransferHistory()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mx-transfer-" + UUID().uuidString)
        let file = dir.appendingPathComponent("a.bin")
        // canReveal 只认可真实存在的本地文件：夹具必须真正落盘。
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? Data([1]).write(to: file)
        defer { try? FileManager.default.removeItem(at: dir) }
        for i in 0..<35 {
            history.add(MXTransferRecord(direction: i == 0 ? .zmodemSend : .zmodemReceive,
                                         phase: i == 0 ? .failed : .completed,
                                         fileName: "a.bin", destination: "user@10.0.0.1",
                                         transferredBytes: i, files: [file]))
        }
        XCTAssertEqual(history.records.count, MXTransferHistory.maxRecords)
        let newest = try? XCTUnwrap(history.records.first)
        XCTAssertEqual(newest?.transferredBytes, 34)
        XCTAssertTrue(newest?.canReveal == true)
        XCTAssertFalse(newest?.canRetrySend == true)
        let failed = MXTransferRecord(direction: .zmodemSend, phase: .cancelled,
                                      fileName: "a.bin", destination: "本地终端",
                                      transferredBytes: 0, files: [file])
        XCTAssertTrue(failed.canRetrySend)
        XCTAssertTrue(failed.menuTitle.contains("ZModem 发送"))
        history.clear()
        XCTAssertTrue(history.records.isEmpty)
    }

    func testStatusBarDrawsAcrossThemesWithoutCrash() {
        let bar = MXStatusBarView(frame: NSRect(x: 0, y: 0, width: 600, height: MXMetrics.statusBarHeight))
        bar.statusText = "就绪"
        bar.detailText = "user@10.0.0.1 · 2 个会话"
        for mode in [MXThemeMode.dark, .light] {
            MXTheme.mode = mode
            bar.statusText = "10.0.0.1/user"
            drawOffscreen(bar)
        }
        XCTAssertEqual(bar.statusText, "10.0.0.1/user")
        XCTAssertEqual(bar.isFlipped, true)
    }

    func testTerminalSelectionAndCommandC() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let view = MXTerminalView(paneID: UUID())
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        window.contentView?.addSubview(view)
        window.layoutIfNeeded()
        view.feed(Data("hello user@10.0.0.1\r\n".utf8))
        let charWidth = ("M" as NSString).size(withAttributes: [.font: MXTheme.terminalFont]).width
        func mouseEvent(_ type: NSEvent.EventType, col: Int, row: Int) -> NSEvent {
            let point = view.convert(NSPoint(x: CGFloat(col) * charWidth + 1,
                                             y: CGFloat(row) * MXMetrics.terminalRowHeight + 5), to: nil)
            return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                      timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                      eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        view.mouseDown(with: mouseEvent(.leftMouseDown, col: 0, row: 0))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, col: 4, row: 0))
        view.mouseUp(with: mouseEvent(.leftMouseUp, col: 4, row: 0))
        XCTAssertEqual(view.selectedText, "hello")
        view.feed(Data("more\r\n".utf8))
        XCTAssertEqual(view.selectedText, "", "输出滚屏后旧选区锚点必须失效")
        view.feed(Data("hello user@10.0.0.1\r\n".utf8))
        view.mouseDown(with: mouseEvent(.leftMouseDown, col: 0, row: 0))
        view.mouseDragged(with: mouseEvent(.leftMouseDragged, col: 4, row: 0))
        view.mouseUp(with: mouseEvent(.leftMouseUp, col: 4, row: 0))
        drawOffscreen(view)

        let old = NSPasteboard.general.string(forType: .string)
        defer { if let old { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(old, forType: .string) } }
        let copy = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                    characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8)!
        view.keyDown(with: copy)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "hello")
    }

    func testSFTPPanelPrefillAndModeSwitch() {
        let panel = MXSFTPPanelView(frame: NSRect(x: 0, y: 0, width: 244, height: 600))
        panel.prefill(host: "10.0.0.1", port: 2222, user: "user", sessionKey: "Bookmarks\\Demo")
        XCTAssertEqual(panel.sessionKey, "Bookmarks\\Demo")
        panel.setMode(.remote)
        XCTAssertFalse(panel.isRemoteConnected)
        panel.disconnectRemote()
        panel.setMode(.local)
        panel.applyTheme()
    }

    func testReconnectControllerInitialState() {
        let config = SSHConfig(host: "10.0.0.1", port: 22, user: "user", authMethod: .custom)
        let controller = MXSSHReconnectController(config: config)
        XCTAssertEqual(controller.state, .disconnected)
        controller.stop()
        XCTAssertEqual(controller.state, .disconnected)
    }

    // MARK: - 宽字符与流式 UTF-8

    func testWideCharactersOccupyTwoColumns() {
        let screen = TermScreen(cols: 20, rows: 4)
        screen.feed("A你好🙂B")
        let line = screen.lines[0]
        XCTAssertEqual(line[0].ch, "A")
        XCTAssertEqual(line[0].displayWidth, 1)
        XCTAssertEqual(line[1].ch, "你")
        XCTAssertEqual(line[1].displayWidth, 2)
        XCTAssertTrue(line[2].isWideContinuation)
        XCTAssertEqual(line[3].ch, "好")
        XCTAssertEqual(line[3].displayWidth, 2)
        XCTAssertTrue(line[4].isWideContinuation)
        XCTAssertEqual(line[5].ch, "🙂")
        XCTAssertEqual(line[5].displayWidth, 2)
        XCTAssertTrue(line[6].isWideContinuation)
        XCTAssertEqual(line[7].ch, "B")
        XCTAssertTrue(screen.plainText.contains("A你好🙂B"))
    }

    func testStreamingUTF8AcrossChunks() {
        let screen = TermScreen(cols: 20, rows: 4)
        let bytes = Array("中文A".utf8)
        screen.feed(Data(bytes[0..<2]))
        XCTAssertEqual(screen.lines[0][0].ch, " ")
        screen.feed(Data(bytes[2..<5]))
        screen.feed(Data(bytes[5...]))
        XCTAssertTrue(screen.plainText.contains("中文A"))
        XCTAssertEqual(screen.lines[0][0].ch, "中")
        XCTAssertEqual(screen.lines[0][2].ch, "文")
        XCTAssertEqual(screen.lines[0][4].ch, "A")
    }

    // MARK: - SFTP 布局与配置

    func testSFTPRemoteLayoutKeepsButtonsAtIntrinsicHeight() {
        let panel = MXSFTPPanelView(frame: NSRect(x: 0, y: 0, width: 208, height: 689))
        panel.setMode(.remote)
        panel.layoutSubtreeIfNeeded()
        let buttons = panel.subviews.compactMap { $0 as? NSButton }
        func visible(_ title: String) -> NSButton? {
            buttons.first { $0.title == title && !$0.isHidden }
        }
        XCTAssertEqual(visible("连接")?.frame.height, 24)
        XCTAssertEqual(visible("下载")?.frame.height, 24)
        XCTAssertEqual(visible("下载")?.frame.minY, 178)
        XCTAssertEqual(visible("新建目录")?.frame.minY, 206)
        XCTAssertEqual(visible("重命名")?.frame.minY, 206)
        XCTAssertEqual(visible("删除")?.frame.minY, 234)
        XCTAssertEqual(visible("刷新")?.frame.minY, 234)
        XCTAssertEqual(visible("上传")?.isEnabled, false)
        let scroll = panel.subviews.compactMap { $0 as? NSScrollView }.first
        XCTAssertGreaterThanOrEqual(scroll?.frame.minY ?? 0, 262)
        if let scroll = scroll, let scrollIndex = panel.subviews.firstIndex(of: scroll) {
            for button in buttons where !button.isHidden {
                if let index = panel.subviews.firstIndex(of: button) {
                    XCTAssertLessThan(scrollIndex, index, "滚动视图必须在按钮下层")
                }
            }
        }
    }

    func testSFTPConfigDefaultsAndPrivateKeyFields() {
        let config = SftpConfig(host: "10.0.0.1", user: "user", password: nil,
                                privateKeyPath: "/tmp/id_ed25519", privateKeyPassphrase: "unused")
        XCTAssertEqual(config.port, 22)
        XCTAssertEqual(config.connectTimeout, 30)
        XCTAssertEqual(config.idleTimeout, 60)
        XCTAssertEqual(config.retryCount, 1)
        XCTAssertEqual(config.privateKeyPath, "/tmp/id_ed25519")
    }

    // MARK: - SSH 密钥

    func testRSAPrivateKeyParseAndSignatures() throws {
        let sshKeygen = "/usr/bin/ssh-keygen"
        guard FileManager.default.isExecutableFile(atPath: sshKeygen) else {
            throw XCTSkip("缺少 ssh-keygen，跳过 RSA 解析测试")
        }
        let dir = NSTemporaryDirectory() + "MacXtermRSA-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let keyPath = dir + "/id_rsa"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshKeygen)
        process.arguments = ["-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", keyPath]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let parsed = try OpenSSHKey.parse(path: keyPath)
        XCTAssertEqual(parsed.algorithm, .rsa)
        XCTAssertNil(parsed.privateKey)
        let rsa = try XCTUnwrap(parsed.rsaKey)
        XCTAssertEqual(rsa.keySizeBits, 2048)
        let payload = Data("MacXterm RSA test".utf8)
        var signatures: [String: Data] = [:]
        for algorithm in ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"] {
            let wire = try rsa.signature(for: payload, algorithm: algorithm)
            // SSH 签名线格式：string<algorithm> + string<signature>。
            var reader = WireReader(wire)
            XCTAssertEqual(reader.string(), algorithm)
            XCTAssertEqual(reader.bytes()?.count, 256)
            signatures[algorithm] = wire
        }
        XCTAssertNotEqual(signatures["rsa-sha2-256"], signatures["rsa-sha2-512"])
        XCTAssertThrowsError(try rsa.signature(for: payload, algorithm: "rsa-md5"))
    }

    func testEncryptedKeyDecryptsWithCorrectPassphraseAndRejectsWrong() throws {
        let sshKeygen = "/usr/bin/ssh-keygen"
        guard FileManager.default.isExecutableFile(atPath: sshKeygen) else {
            throw XCTSkip("缺少 ssh-keygen，跳过加密私钥测试")
        }
        let dir = NSTemporaryDirectory() + "MacXtermKey-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let keyPath = dir + "/id_ed25519"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshKeygen)
        process.arguments = ["-q", "-t", "ed25519", "-N", "passphrase-for-test", "-f", keyPath]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let parsed = try OpenSSHKey.parse(path: keyPath, passphrase: "passphrase-for-test")
        XCTAssertNotNil(parsed.privateKey, "bcrypt 加密的 Ed25519 私钥应解密并得到可用私钥")
        XCTAssertNil(parsed.rsaKey)
        XCTAssertThrowsError(try OpenSSHKey.parse(path: keyPath, passphrase: "definitely-wrong")) { error in
            guard case SSHError.keyLoadFailed(let message) = error else {
                XCTFail("错误口令应报告 keyLoadFailed，实际：\(error)")
                return
            }
            XCTAssertTrue(message.contains("口令") || message.contains("bcrypt") || message.contains("解密"))
        }
    }

    // MARK: - 复核回归

    func testWideCharAtRightEdgeSurvivesEraseLine() {
        let screen = TermScreen(cols: 6, rows: 3)
        screen.feed("abcd你")
        XCTAssertEqual(screen.cursorX, 6)
        screen.feed("\u{1B}[K")
        screen.feed("\u{1B}[1K")
        screen.feed("\u{1B}[J")
        XCTAssertEqual(screen.cursorX, 6)
    }

    func testInvalidUTF8DoesNotSwallowEscapeSequence() {
        let screen = TermScreen(cols: 10, rows: 3)
        screen.feed(Data([0xC3, 0x1B, 0x5B, 0x33, 0x31, 0x6D, 0x58]))
        let line = screen.lines[0]
        XCTAssertEqual(line[1].ch, "X")
        XCTAssertEqual(line[1].fg, 1)
        XCTAssertEqual(screen.cursorX, 2)
    }

    func testTruncatedUTF8WaitsForContinuationThenDecodes() {
        let screen = TermScreen(cols: 10, rows: 3)
        screen.feed(Data([0xE4, 0xB8]))
        XCTAssertEqual(screen.lines[0][0].ch, " ")
        screen.feed(Data([0xAD, 0x5A]))
        XCTAssertEqual(screen.lines[0][0].ch, "中")
        XCTAssertEqual(screen.lines[0][2].ch, "Z")
    }

    func testTextPresentationSymbolsAreSingleColumn() {
        XCTAssertEqual(TermScreen.Cell.measureDisplayWidth("✓"), 1)
        XCTAssertEqual(TermScreen.Cell.measureDisplayWidth("❤"), 1)
        XCTAssertEqual(TermScreen.Cell.measureDisplayWidth("✓\u{FE0F}"), 2)
        XCTAssertEqual(TermScreen.Cell.measureDisplayWidth("❤\u{FE0F}"), 2)
        XCTAssertEqual(TermScreen.Cell.measureDisplayWidth("✅"), 2)
        XCTAssertEqual(TermScreen.Cell.measureDisplayWidth("你"), 2)
    }

    func testSafeLocalURLRejectsTraversalAndSymlinks() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("MacXtermSFTP-" + UUID().uuidString)
        let outside = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("MacXtermOutside-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(at: outside)
        }
        let normal = try SftpRecursiveTransfer.safeLocalURL(in: base, childName: "report.txt")
        XCTAssertEqual(normal.standardizedFileURL.path, base.appendingPathComponent("report.txt").standardizedFileURL.path)
        for name in ["", ".", "..", "../escape", "a/b", "/etc/passwd", "~root", "bad\0name"] {
            XCTAssertThrowsError(try SftpRecursiveTransfer.safeLocalURL(in: base, childName: name), "应拒绝名称 \(name)")
        }
        try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertThrowsError(try SftpRecursiveTransfer.safeLocalURL(in: base, childName: "link")) { error in
            XCTAssertEqual(error as? MXSFTPPathError, .symlink("link"))
        }
        let sub = base.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("deep"), withDestinationURL: outside)
        XCTAssertThrowsError(try SftpRecursiveTransfer.safeLocalURL(in: sub, childName: "deep"))
    }

    func testTabStripKeepsButtonsInsideNarrowAndCrowdedWindows() {
        let ids = (0..<12).map { _ in UUID() }
        func tabs(_ count: Int) -> [MXTabStripView.TabItem] {
            (0..<count).map { MXTabStripView.TabItem(id: ids[$0], title: "tab-\($0)", isHome: false) }
        }
        for (width, count) in [(800.0, 3), (1200.0, 6), (1200.0, 12)] {
            let strip = MXTabStripView(frame: NSRect(x: 0, y: 0, width: width, height: 24))
            strip.render(tabs: tabs(count), activeID: ids[0])
            let buttons = strip.subviews.compactMap { $0 as? NSButton }.filter { $0.toolTip != nil || !$0.title.isEmpty || $0.tag > 0 || $0.attributedTitle.length > 0 }
            let plus = buttons.first { $0.toolTip == "新建终端" && $0.frame.width == 34 }
            XCTAssertNotNil(plus)
            if let plus { XCTAssertLessThanOrEqual(plus.frame.maxX, width, "加号越界 width=\(width) count=\(count)") }
            let tabsAndClose = strip.subviews.compactMap { $0 as? NSButton }.filter { $0.toolTip == "关闭标签" || $0.tag > 0 || $0.title.hasPrefix("tab-") || $0.attributedTitle.string.hasPrefix("tab-") }
            XCTAssertFalse(tabsAndClose.isEmpty)
            for button in tabsAndClose {
                XCTAssertGreaterThanOrEqual(button.frame.minX, 306)
                XCTAssertLessThanOrEqual(button.frame.maxX, width - 34 - 6, "标签或关闭按钮越界 width=\(width) count=\(count)")
            }
            let sorted = tabsAndClose.sorted { $0.frame.minX < $1.frame.minX }
            for (a, b) in zip(sorted, sorted.dropFirst()) {
                XCTAssertLessThanOrEqual(a.frame.maxX, b.frame.minX)
            }
            if count == 12 {
                let crowded = MXTabStripView(frame: NSRect(x: 0, y: 0, width: 1200, height: 24))
                crowded.render(tabs: tabs(count), activeID: ids[11])
                XCTAssertTrue(crowded.subviews.compactMap { $0 as? NSButton }.contains { $0.tag == 11 && $0.attributedTitle.string.hasPrefix("tab-") },
                              "拥挤时活动标签仍应可见")
            }
        }
    }

    func testRSASignaturesVerifyWithPublicKey() throws {
        let sshKeygen = "/usr/bin/ssh-keygen"
        guard FileManager.default.isExecutableFile(atPath: sshKeygen) else {
            throw XCTSkip("缺少 ssh-keygen，跳过 RSA 验签测试")
        }
        let dir = NSTemporaryDirectory() + "MacXtermRSAVerify-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let keyPath = dir + "/id_rsa"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshKeygen)
        process.arguments = ["-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", keyPath]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let rsa = try XCTUnwrap(try OpenSSHKey.parse(path: keyPath).rsaKey)
        var blobReader = WireReader(rsa.publicKeyBlob)
        XCTAssertEqual(blobReader.string(), "ssh-rsa")
        let e = try XCTUnwrap(blobReader.bytes())
        let n = try XCTUnwrap(blobReader.bytes())
        let der = derSequence(derInteger(n) + derInteger(e))
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic
        ]
        var keyError: Unmanaged<CFError>?
        let publicKey = try XCTUnwrap(SecKeyCreateWithData(der as CFData, attributes as CFDictionary, &keyError))
        let payload = Data("MacXterm RSA verify".utf8)
        let cases: [(String, Data, SecKeyAlgorithm)] = [
            ("rsa-sha2-512", Data(SHA512.hash(data: payload)), .rsaSignatureDigestPKCS1v15SHA512),
            ("rsa-sha2-256", Data(SHA256.hash(data: payload)), .rsaSignatureDigestPKCS1v15SHA256),
            ("ssh-rsa", Data(Insecure.SHA1.hash(data: payload)), .rsaSignatureDigestPKCS1v15SHA1)
        ]
        for (algorithm, digest, secAlgorithm) in cases {
            var reader = WireReader(try rsa.signature(for: payload, algorithm: algorithm))
            XCTAssertEqual(reader.string(), algorithm)
            let signature = try XCTUnwrap(reader.bytes())
            var error: Unmanaged<CFError>?
            XCTAssertTrue(SecKeyVerifySignature(publicKey, secAlgorithm, digest as CFData, signature as CFData, &error),
                          "\(algorithm) 验签失败")
        }
    }
}

private func derLength(_ n: Int) -> Data {
    if n < 128 { return Data([UInt8(n)]) }
    var bytes: [UInt8] = []
    var value = n
    while value > 0 {
        bytes.insert(UInt8(value & 0xff), at: 0)
        value >>= 8
    }
    return Data([0x80 | UInt8(bytes.count)] + bytes)
}

private func derInteger(_ input: Data) -> Data {
    var bytes = [UInt8](input)
    while bytes.count > 1, bytes.first == 0 { bytes.removeFirst() }
    if let first = bytes.first, first & 0x80 != 0 { bytes.insert(0, at: 0) }
    return Data([0x02]) + derLength(bytes.count) + Data(bytes)
}

private func derSequence(_ content: Data) -> Data {
    Data([0x30]) + derLength(content.count) + content
}

private struct WireReader {
    private let data: Data
    private var offset = 0
    init(_ data: Data) { self.data = data }
    mutating func bytes() -> Data? {
        guard data.count >= offset + 4 else { return nil }
        let length = data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
        offset += 4
        guard data.count >= offset + length else { return nil }
        let slice = data[offset..<offset + length]
        offset += length
        return Data(slice)
    }
    mutating func string() -> String? {
        bytes().flatMap { String(data: $0, encoding: .utf8) }
    }
}
