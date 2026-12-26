import XCTest
import Foundation
import Darwin
@testable import MacXterm

final class TabManagerTests: XCTestCase {
    private func assertReaped(_ pid: pid_t) {
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        let error = errno
        XCTAssertEqual(result, -1)
        XCTAssertEqual(error, ECHILD)
    }

    func testNestedSplitsSelectionBindingAndCleanup() throws {
        let manager = TabManager()
        let path = SessionPath(["local", "first"])
        let first = try XCTUnwrap(manager.createTab(sessionPath: path, command: "/bin/cat"))
        let a = first.activePaneID
        let b = try XCTUnwrap(manager.split(a, axis: .horizontal, command: "/bin/cat"))
        let c = try XCTUnwrap(manager.split(b, axis: .vertical, command: "/bin/cat"))
        let pids = try [a, b, c].map { try XCTUnwrap(manager.processIdentifier(for: $0)) }
        XCTAssertEqual(Set(pids).count, 3)
        let second = try XCTUnwrap(manager.createTab(command: "/bin/cat"))
        let other = SessionPath(["second"])
        manager.bind(other, to: second.id)
        manager.selectTab(first.id)
        XCTAssertEqual(manager.activeTab?.sessionPath, path)
        XCTAssertEqual(manager.activeTab?.activePaneID, c)
        XCTAssertEqual(manager.activeTab?.layout, .split(.horizontal, .pane(a), .split(.vertical, .pane(b), .pane(c))))
        manager.selectPane(b)
        manager.closePane(c)
        assertReaped(pids[2])
        XCTAssertEqual(manager.activeTab?.layout, .split(.horizontal, .pane(a), .pane(b)))
        XCTAssertEqual(manager.activeTab?.activePaneID, b)
        manager.closeTab(first.id)
        assertReaped(pids[0])
        assertReaped(pids[1])
        XCTAssertFalse(manager.write("closed", to: a))
        XCTAssertEqual(manager.activeTab?.sessionPath, other)
        XCTAssertTrue(manager.write("still alive\n", to: second.activePaneID))
        manager.closePane(second.activePaneID)
        XCTAssertTrue(manager.tabs.isEmpty)
        XCTAssertNil(manager.activeTabID)
    }

    @MainActor
    func testExplicitTargetsAndNaturalExit() async throws {
        let manager = TabManager()
        var output: [UUID: Data] = [:]
        manager.onOutput = { id, data in output[id, default: Data()].append(data) }
        let a = try XCTUnwrap(manager.createTab(command: "/bin/sh")?.activePaneID)
        let b = try XCTUnwrap(manager.split(a, axis: .vertical, command: "/bin/sh"))
        let c = try XCTUnwrap(manager.createTab(command: "/bin/sh")?.activePaneID)
        let pid = try XCTUnwrap(manager.processIdentifier(for: b))
        let batch = "printf 'BATCH%s\\n' _OK\n"
        XCTAssertTrue(manager.write(batch, to: Set<UUID>()).isEmpty)
        XCTAssertEqual(manager.write(batch, to: [a, c, UUID()]), Set([a, c]))
        XCTAssertTrue(manager.write("printf 'PRIVATE%s\\n' _OK\n", to: b))
        func text(_ id: UUID) -> String { String(decoding: output[id] ?? Data(), as: UTF8.self) }
        await assertPTYEvent({ text(a).contains("BATCH_OK") && text(c).contains("BATCH_OK") && text(b).contains("PRIVATE_OK") })
        XCTAssertFalse(text(b).contains("BATCH_OK"))
        XCTAssertFalse(text(a).contains("PRIVATE_OK"))
        XCTAssertFalse(text(c).contains("PRIVATE_OK"))
        XCTAssertTrue(manager.write("exit\n", to: b))
        await assertPTYEvent({ manager.tabs.first?.layout == .pane(a) })
        assertReaped(pid)
        XCTAssertEqual(manager.activeTab?.activePaneID, c)
    }
}
