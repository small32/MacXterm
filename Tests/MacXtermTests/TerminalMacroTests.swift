import XCTest
@testable import MacXterm

final class TerminalMacroTests: XCTestCase {
    func testTimingAndExplicitRecording() throws {
        var recorder = MacroRecorder()
        recorder.record("ignored", sensitive: false)
        recorder.start()
        let start = ContinuousClock.now
        recorder.record("ls", sensitive: false, at: start)
        recorder.record("secret", sensitive: true, at: start + .seconds(1))
        recorder.record("\r", sensitive: false, at: start + .seconds(2))
        let macro = recorder.stop()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(macro.steps.map(\.delay), [.zero, .seconds(2)])
        XCTAssertEqual(macro.steps.map(\.text), ["ls", "\r"])
        let data = try JSONEncoder().encode(macro)
        XCTAssertEqual(try JSONDecoder().decode(TerminalMacro.self, from: data), macro)
        XCTAssertTrue(recorder.stop().steps.isEmpty)
    }

    @MainActor
    func testPlaybackStopsWhenTargetCloses() async {
        var recorder = MacroRecorder()
        recorder.start()
        let time = ContinuousClock.now
        for text in ["a", "b", "c"] { recorder.record(text, sensitive: false, at: time) }
        var received: [String] = []
        do {
            try await recorder.stop().play { received.append($0); return $0 != "b" }
            XCTFail("应停止回放")
        } catch {
            XCTAssertEqual(error as? TerminalMacro.PlaybackError, .targetClosed)
        }
        XCTAssertEqual(received, ["a", "b"])
    }

    @MainActor
    func testPlaybackTargetsBoundPane() async throws {
        let manager = TabManager()
        let first = try XCTUnwrap(manager.createTab(command: "/bin/sh"))
        let second = try XCTUnwrap(manager.createTab(command: "/bin/sh"))
        var output: [UUID: Data] = [:]
        manager.onOutput = { output[$0, default: Data()].append($1) }
        var recorder = MacroRecorder()
        recorder.start()
        recorder.record("printf 'MACRO%s\\n' _OK\n", sensitive: false)
        try await recorder.stop().play(in: manager, paneID: first.activePaneID)
        await assertPTYEvent({ String(decoding: output[first.activePaneID] ?? Data(), as: UTF8.self).contains("MACRO_OK") })
        XCTAssertEqual(manager.activeTabID, second.id)
        XCTAssertFalse(String(decoding: output[second.activePaneID] ?? Data(), as: UTF8.self).contains("MACRO_OK"))
    }

    @MainActor
    func testCancelPlayback() async {
        var recorder = MacroRecorder()
        recorder.start()
        recorder.record("a", sensitive: false)
        let macro = recorder.stop()
        let task = Task { @MainActor in try await macro.play { _ in XCTFail(); return true } }
        task.cancel()
        do { try await task.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError) }
    }
}
