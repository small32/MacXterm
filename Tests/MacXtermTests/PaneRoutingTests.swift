import AppKit
import XCTest
@testable import MacXterm

final class PaneRoutingTests: XCTestCase {
    @MainActor
    func testBackgroundTransferDoesNotReplaceForegroundStatusOrAction() async throws {
        let controller = MXMainWindowController(storeURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let manager = controller.tabManager
        let root = try XCTUnwrap(controller.window?.contentView)
        let bar = try XCTUnwrap(root.subviews.compactMap { $0 as? MXStatusBarView }.first)
        let a = manager.createRemoteTab(pane: UUID(), sessionPath: SessionPath(["A"]), write: { _ in true }, resize: { _, _ in })
        controller.presentingTab(a.id)
        let background = try XCTUnwrap(controller.window?.firstResponder as? MXTerminalView)
        let b = manager.createRemoteTab(pane: UUID(), sessionPath: SessionPath(["B"]), write: { _ in true }, resize: { _, _ in })
        controller.presentingTab(b.id)
        defer { controller.closeTab(a.id); controller.closeTab(b.id) }
        bar.statusText = "B"
        bar.actionTitle = "B 的操作"
        background.zModemConfiguration.makeEngine = { _ in throw CocoaError(.fileReadUnknown) }
        background.feed(Data(ZModemStreamRouter.headerPrefix + [0x31]))
        await assertPTYEvent({ background.zModemSummary != nil && !background.isZModemTransferActive })
        XCTAssertEqual(bar.statusText, "B")
        XCTAssertEqual(bar.actionTitle, "B 的操作")
        controller.presentingTab(a.id)
        XCTAssertEqual(bar.statusText, background.zModemStatusText ?? "")
        XCTAssertNil(bar.actionTitle)
        controller.showHome()
        XCTAssertEqual(bar.statusText, "就绪")
    }

    @MainActor
    func testQuickConnectionsKeepAccountsSeparateAndPreserveLegacySession() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sessions.tsv")
        let controller = MXMainWindowController(storeURL: url)
        var alice = try XCTUnwrap(MXMainWindowController.quickSession("alice@host"))
        alice.path = SessionPath(["Quick-host"])
        alice.name = alice.path.name
        try SessionStore.update(at: url) { $0.add(alice) }
        let bob = try XCTUnwrap(MXMainWindowController.quickSession("bob@host"))
        XCTAssertEqual(try controller.recordSessionUse(bob, quick: true)?.conn.user, "bob")
        let again = try XCTUnwrap(MXMainWindowController.quickSession("alice@host"))
        XCTAssertEqual(try controller.recordSessionUse(again, quick: true)?.path, alice.path)
        let store = try SessionStore.load(from: url).get().0
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.sessions[alice.path.key]?.conn.user, "alice")
        XCTAssertEqual(MXMainWindowController.quickSession("host")?.conn.user, NSUserName())
        for input in ["", "alice@", "@host", "a@b@c", "bad host"] {
            XCTAssertNil(MXMainWindowController.quickSession(input))
        }
    }

    @MainActor
    func testRemoteInputsNeverFallBackToLocalShell() async throws {
        let manager = TabManager()
        var received = [Data]()
        var connected = true
        let pane = UUID()
        let remote = manager.createRemoteTab(pane: pane, sessionPath: SessionPath(["remote"]), write: {
            guard connected else { return false }
            received.append($0)
            return true
        }, resize: { _, _ in })
        XCTAssertNil(manager.processIdentifier(for: pane))
        XCTAssertTrue(manager.write(data: Data([0xff]), to: pane))
        let macro = TerminalMacro(steps: [.init(delay: .zero, text: "macro")])
        try await macro.play(in: manager, paneID: pane)
        XCTAssertEqual(manager.write("batch", to: Set([pane])), Set([pane]))
        connected = false
        XCTAssertFalse(manager.write("offline", to: pane))
        manager.closeTab(remote.id)
        connected = true
        XCTAssertFalse(manager.write("closed", to: pane))
        XCTAssertEqual(received, [Data([0xff]), Data("macro".utf8), Data("batch".utf8)])
    }

    @MainActor
    func testWindowRetainsBackgroundOutputAndSynchronizesSplitFocus() async throws {
        _ = NSApplication.shared
        let controller = MXMainWindowController(storeURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let manager = controller.tabManager
        let window = try XCTUnwrap(controller.window)
        let a = manager.createRemoteTab(pane: UUID(), sessionPath: SessionPath(["A"]), write: { _ in true }, resize: { _, _ in })
        controller.presentingTab(a.id)
        defer { controller.closeTab(a.id) }
        let first = try XCTUnwrap(window.firstResponder as? MXTerminalView)
        let split = try XCTUnwrap(first.superview as? MXTerminalSplitView)
        split.feed(paneID: a.activePaneID, data: Data("before".utf8))
        let b = try XCTUnwrap(manager.createTab(command: "/bin/sh"))
        controller.presentingTab(b.id)
        XCTAssertTrue(first.isHidden)
        split.feed(paneID: a.activePaneID, data: Data("background".utf8))
        XCTAssertTrue(manager.write("exit\n", to: b.activePaneID))
        await assertPTYEvent({ manager.tabs.count == 1 })
        XCTAssertTrue(window.firstResponder === first)
        XCTAssertEqual(split.subviews.count, 1)
        XCTAssertTrue(first.screen.fullText.contains("beforebackground"))
        controller.splitPane(axis: .horizontal)
        XCTAssertEqual(split.subviews.count, 2)
        XCTAssertFalse(window.firstResponder === first)
        XCTAssertTrue(window.makeFirstResponder(first))
        XCTAssertEqual(manager.activeTab?.activePaneID, a.activePaneID)
        controller.splitPane(axis: .vertical)
        XCTAssertEqual(split.subviews.count, 3)
        XCTAssertEqual((window.firstResponder as? MXTerminalView)?.paneID, manager.activeTab?.activePaneID)
    }
}
