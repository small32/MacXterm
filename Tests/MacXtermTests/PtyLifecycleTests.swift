import XCTest
import Darwin
import Foundation
@testable import MacXterm

@MainActor
func assertPTYEvent(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(condition(), file: file, line: line)
}

final class PtyLifecycleTests: XCTestCase {

    private func gone(_ pid: pid_t) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }

    @MainActor
    func testNaturalExitAndRestart() async {
        let session = PtySession()
        var exits = 0
        var output = Data()
        session.onOutput = { output.append($0) }
        session.onExit = { exits += 1 }
        XCTAssertTrue(session.start(command: "/bin/sh"))
        guard let pid = session.processIdentifier else { XCTFail("Missing child"); return }
        session.write("printf 'done%s\\n' 123; exit\n")
        await assertPTYEvent({ exits == 1 })
        XCTAssertTrue(String(decoding: output, as: UTF8.self).contains("done123"))
        XCTAssertTrue(gone(pid))
        XCTAssertNil(session.processIdentifier)
        XCTAssertTrue(session.start(command: "/bin/cat"))
        XCTAssertFalse(session.start())
        session.terminate()
        session.terminate()
        await assertPTYEvent({ exits == 2 })
        XCTAssertFalse(session.isRunning)
    }

    @MainActor
    func testIgnoredTerminationAndConcurrentClose() async {
        let session = PtySession()
        var output = Data()
        var exits = 0
        session.onOutput = { output.append($0) }
        session.onExit = { exits += 1 }
        XCTAssertTrue(session.start(command: "/bin/sh"))
        guard let pid = session.processIdentifier else { XCTFail("Missing child"); return }
        session.write("trap '' TERM HUP; printf 'ready%s\\n' 123; while :; do read x; done\n")
        await assertPTYEvent({ String(decoding: output, as: UTF8.self).contains("ready123") })
        let start = ContinuousClock.now
        exerciseConcurrentClose(session)
        XCTAssertTrue(ContinuousClock.now - start < .milliseconds(180))
        XCTAssertNil(session.processIdentifier)
        await assertPTYEvent({ exits == 1 })
        XCTAssertTrue(gone(pid))
    }

    private func exerciseConcurrentClose(_ session: PtySession) {
        DispatchQueue.concurrentPerform(iterations: 12) { i in
            switch i % 3 {
            case 0: session.terminate()
            case 1: session.resize(cols: 80, rows: 24)
            default: session.write("input\n")
            }
        }
    }

    @MainActor
    func testDeinitReapsChildUnderBackpressure() async {
        var session: PtySession? = PtySession()
        XCTAssertTrue(session!.start(command: "/bin/cat"))
        guard let pid = session?.processIdentifier else { XCTFail("Missing child"); return }
        XCTAssertEqual(kill(pid, SIGSTOP), 0)
        session?.write(String(repeating: "x", count: 262144))
        session = nil
        await assertPTYEvent({ self.gone(pid) })
    }

    /// 本地 PTY 的 ZModem 回写必须走原始字节通道：非法 UTF-8 序列不能被文本解码替换。
    @MainActor
    func testRawBinaryWritePreservesInvalidUTF8Bytes() async {
        let session = PtySession()
        var output = Data()
        session.onOutput = { output.append($0) }
        XCTAssertTrue(session.start(command: "/bin/sh"))
        session.write("stty raw -echo; exec cat\n")
        await assertPTYEvent({ !output.isEmpty })
        try? await Task.sleep(for: .milliseconds(400))
        let baseline = output.count
        let payload = Data([0x00, 0xFF, 0xFE, 0x80, 0xC3, 0x28, 0x18, 0x0D, 0x09, 0x7F, 0x9F, 0x0A, 0x1A, 0x5A])
        session.write(data: payload)
        await assertPTYEvent({ output.count >= baseline + payload.count })
        let echoed = output.count >= baseline + payload.count ? output.subdata(in: baseline..<(baseline + payload.count)) : Data()
        XCTAssertEqual(echoed, payload)
        session.terminate()
    }

}
