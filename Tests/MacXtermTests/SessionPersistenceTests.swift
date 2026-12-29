import AppKit
import XCTest
@testable import MacXterm

final class SessionPersistenceTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func testImportMergesAndEmptyReplacementIsNoOp() throws {
        let dir = try makeDirectory()
        let url = dir.appendingPathComponent("sessions.tsv")
        let ini = dir.appendingPathComponent("input.ini")
        var service = SessionService()
        try Data("[Bookmarks]\nA=#109#0%one%22%alice\n".utf8).write(to: ini)
        XCTAssertEqual(try service.importINI(path: ini, savingTo: url), 1)
        try Data("[Bookmarks]\nA=#109#0%changed%22%alice\nB=#105#14%Ubuntu%\n".utf8).write(to: ini)
        service = SessionService()
        XCTAssertEqual(try service.importINI(path: ini, savingTo: url), 1)
        XCTAssertEqual(service.store.sessions["Bookmarks\\A"]?.conn.host, "one")
        XCTAssertEqual(service.store.sessions.count, 2)
        let before = try Data(contentsOf: url)
        try Data("[Other]\n".utf8).write(to: ini)
        for replace in [false, true] {
            XCTAssertEqual(try service.importINI(path: ini, savingTo: url, replace: replace), 0)
            XCTAssertEqual(try Data(contentsOf: url), before)
        }
        try Data("[Bookmarks]\nB=#105#14%Ubuntu%\n".utf8).write(to: ini)
        XCTAssertEqual(try service.importINI(path: ini, savingTo: url, replace: true), 1)
        XCTAssertEqual(try SessionStore.load(from: url).get().0.list().map(\.name), ["B"])
    }

    func testInvalidStoreNeverOverwritten() throws {
        let url = try makeDirectory().appendingPathComponent("sessions.tsv")
        for bytes in [Data("bad\trow\n".utf8), Data([0xff, 0xff])] {
            try bytes.write(to: url)
            XCTAssertThrowsError(try SessionStore.update(at: url) { current in
                current.add(Session(name: "new", kind: .ssh, host: "test", port: 22))
            })
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testReservedSessionPathsRoundTrip() throws {
        let url = try makeDirectory().appendingPathComponent("sessions.tsv")
        var store = SessionStore()
        for name in ["#work", "settings", "normal"] {
            store.add(Session(name: name, kind: .ssh, host: "test", port: 22))
        }
        try store.save(to: url)
        let (loaded, warnings) = try SessionStore.load(from: url).get()
        XCTAssertEqual(loaded, store)
        XCTAssertTrue(warnings.isEmpty)
    }

    @MainActor
    func testWindowRefreshKeepsTemplateAndExternalEdits() async throws {
        _ = NSApplication.shared
        let dir = try makeDirectory()
        let url = dir.appendingPathComponent("sessions.tsv")
        let ini = dir.appendingPathComponent("input.ini")
        let out = dir.appendingPathComponent("output.ini")
        let text = "[Misc]\n; keep\nX=1\n[Bookmarks]\nWSL=#105#14%Ubuntu-24.04%\nA=#109#0%one%0022%alice\n"
        try Data(text.utf8).write(to: ini)
        let window = MXMainWindowController(storeURL: url)
        try window.importSessionFile(from: ini)
        let key = "Bookmarks\\A"
        var external = try SessionStore.load(from: url).get().0
        let stale = try XCTUnwrap(external.sessions[key])
        external.add(Session(name: "new", kind: .ssh, host: "test", port: 22))
        external.sessions[key]?.options[SessionService.privateKeyPathOption] = "changed"
        try external.save(to: url)
        _ = try window.recordSessionUse(stale)
        let saved = try SessionStore.load(from: url).get().0
        XCTAssertNotNil(saved.sessions["new"])
        XCTAssertNotNil(saved.sessions[key]?.lastUsed)
        XCTAssertEqual(saved.sessions[key]?.options[SessionService.privateKeyPathOption], "changed")
        window.reloadSessions(filter: "A")
        try window.exportSessionFile(to: out)
        let result = try String(contentsOf: out, encoding: .utf8)
        XCTAssertTrue(result.contains("[Misc]\n; keep\nX=1\n"))
        XCTAssertTrue(result.contains("WSL=#105#14%Ubuntu-24.04%\n"))
        XCTAssertTrue(result.contains("A=#109#0%one%0022%alice\n"))
    }
}
