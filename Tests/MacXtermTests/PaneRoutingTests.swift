import AppKit
import XCTest
@testable import MacXterm

final class PaneRoutingTests: XCTestCase {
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
