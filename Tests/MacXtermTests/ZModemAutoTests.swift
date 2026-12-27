import AppKit
import XCTest
@testable import MacXterm

private let zmaReceiveHeader = Data([0x2A, 0x2A, 0x18, 0x42, 0x30, 0x30])
private let zmaSendHeader = Data([0x2A, 0x2A, 0x18, 0x42, 0x30, 0x31])
private let zmaAbort = Data(repeating: 0x18, count: 5)

@MainActor
@discardableResult
private func waitForZModem(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return condition()
}


@MainActor
private func expectZModem(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async {
    let met = await waitForZModem(timeout: timeout, condition)
    XCTAssertTrue(met, file: file, line: line)
}

@discardableResult
private func waitForZModemSync(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.002))
    }
    return condition()
}

private final class ZModemAutoFakeEngine: ZModemEngine, @unchecked Sendable {
    enum ReadStep {
        case data(Data)
        case end
        case failure(Error)
    }

    private let condition = NSCondition()
    private var steps: [ReadStep] = []
    private var stored = Data()
    private var cancels = 0
    private var finishes = 0
    private var waits = 0
    var finishResult: Result<[URL], Error> = .success([])
    var onWrite: ((ZModemAutoFakeEngine, Data) -> Void)?

    var receivedData: Data {
        condition.lock()
        defer { condition.unlock() }
        return stored
    }

    var cancelCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return cancels
    }

    var finishCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return finishes
    }

    var readWaitCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return waits
    }

    func push(_ newSteps: ReadStep...) {
        condition.lock()
        steps.append(contentsOf: newSteps)
        condition.broadcast()
        condition.unlock()
    }

    func writeFromPeer(_ data: Data) throws {
        condition.lock()
        stored.append(data)
        let handler = onWrite
        condition.unlock()
        handler?(self, data)
    }

    func readForPeer() throws -> Data? {
        condition.lock()
        while true {
            if cancels > 0 {
                condition.unlock()
                return nil
            }
            if !steps.isEmpty {
                let step = steps.removeFirst()
                condition.unlock()
                switch step {
                case .data(let data): return data
                case .end: return nil
                case .failure(let error): throw error
                }
            }
            waits += 1
            condition.wait()
        }
    }

    func cancel() {
        condition.lock()
        cancels += 1
        condition.broadcast()
        condition.unlock()
    }

    func finish() throws -> [URL] {
        condition.lock()
        finishes += 1
        let result = finishResult
        condition.broadcast()
        condition.unlock()
        return try result.get()
    }
}

private final class ZModemAutoLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

// MARK: - Pure router

final class ZModemAutoRouterTests: XCTestCase {
    private struct Routed {
        var terminal = Data()
        var begins: [(direction: ZModemDirection, data: Data)] = []
        var transfers = Data()
    }

    private func route(_ chunks: [Data]) -> Routed {
        var router = ZModemStreamRouter()
        var result = Routed()
        for chunk in chunks {
            for event in router.consume(chunk) {
                switch event {
                case .terminal(let data): result.terminal.append(data)
                case .begin(let direction, let data): result.begins.append((direction, data))
                case .transfer(let data): result.transfers.append(data)
                }
            }
        }
        return result
    }

    func testDetectsBothHeadersAcrossEveryByteBoundary() {
        let prefix = Data("banner *** ready\r\n".utf8)
        let body = Data("after-header".utf8)
        for (header, expectedDirection) in [(zmaReceiveHeader, ZModemDirection.receive), (zmaSendHeader, .send)] {
            let full = prefix + header + body
            for split in 0...full.count {
                let result = route([Data(full.prefix(split)), Data(full.dropFirst(split))])
                XCTAssertEqual(result.terminal, prefix, "split \(split)")
                XCTAssertEqual(result.begins.count, 1, "split \(split)")
                XCTAssertEqual(result.begins.first?.direction, expectedDirection, "split \(split)")
                let received = (result.begins.first?.data ?? Data()) + result.transfers
                XCTAssertEqual(received, header + body, "split \(split)")
                XCTAssertTrue((result.begins.first?.data ?? Data()).starts(with: header), "split \(split)")
            }
        }
    }

    func testDetectsHeadersWithRandomChunkingAndByteByByte() {
        let prefix = Data("stars *** and text\r\n".utf8)
        let body = Data((0..<97).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        var seed: UInt64 = 0x5EED_1234_ABCD_9876
        func nextChunkSize() -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % 13) + 1
        }
        for (header, expectedDirection) in [(zmaReceiveHeader, ZModemDirection.receive), (zmaSendHeader, .send)] {
            let full = prefix + header + body
            var byteChunks: [Data] = []
            for byte in full { byteChunks.append(Data([byte])) }
            let byteResult = route(byteChunks)
            XCTAssertEqual(byteResult.terminal, prefix)
            XCTAssertEqual(byteResult.begins.count, 1)
            XCTAssertEqual(byteResult.begins.first?.direction, expectedDirection)
            let byteReceived = (byteResult.begins.first?.data ?? Data()) + byteResult.transfers
            XCTAssertEqual(byteReceived, header + body)

            for _ in 0..<80 {
                var chunks: [Data] = []
                var offset = 0
                while offset < full.count {
                    let end = min(full.count, offset + nextChunkSize())
                    chunks.append(Data(full[offset..<end]))
                    offset = end
                }
                let result = route(chunks)
                XCTAssertEqual(result.terminal, prefix)
                XCTAssertEqual(result.begins.count, 1)
                XCTAssertEqual(result.begins.first?.direction, expectedDirection)
                let received = (result.begins.first?.data ?? Data()) + result.transfers
                XCTAssertEqual(received, header + body)
                XCTAssertTrue((result.begins.first?.data ?? Data()).starts(with: header))
            }
        }
    }

    func testNonTriggerPrefixFlushesVerbatimAndOverlapsKeepCandidate() {
        var router = ZModemStreamRouter()
        let invalid = Data([0x2A, 0x2A, 0x18, 0x42, 0x30, 0x32]) + Data("tail".utf8)
        var events = router.consume(invalid)
        XCTAssertEqual(events.count, 1)
        if case .terminal(let data)? = events.first { XCTAssertEqual(data, invalid) } else { XCTFail("expected terminal bytes") }
        XCTAssertFalse(router.isTransferring)
        XCTAssertTrue(router.pending.isEmpty)

        let overlapping = Data([0x2A, 0x2A, 0x2A, 0x18, 0x42, 0x30, 0x30]) + Data("rest".utf8)
        events = router.consume(overlapping)
        XCTAssertEqual(events.count, 2)
        if case .terminal(let data)? = events.first { XCTAssertEqual(data, Data([0x2A])) } else { XCTFail("expected first star as terminal") }
        if case .begin(let direction, let data)? = events.last {
            XCTAssertEqual(direction, .receive)
            XCTAssertEqual(data, zmaReceiveHeader + Data("rest".utf8))
        } else {
            XCTFail("expected overlapping header detection")
        }

        router.reset()
        events = router.consume(Data([0x2A, 0x2A, 0x18, 0x42, 0x30]))
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(router.pending.count, 5)
        XCTAssertFalse(router.isTransferring)
        events = router.consume(Data([0x32]))
        XCTAssertEqual(events.count, 1)
        if case .terminal(let data)? = events.first {
            XCTAssertEqual(data, Data([0x2A, 0x2A, 0x18, 0x42, 0x30, 0x32]))
        } else {
            XCTFail("mismatched sixth byte must be flushed")
        }
        XCTAssertTrue(router.pending.isEmpty)
    }

    func testTransferIsRawUntilResetAndResetLeavesNoResidue() {
        var router = ZModemStreamRouter()
        let lead = Data("prompt$ ".utf8)
        let events = router.consume(lead + zmaReceiveHeader + Data("A".utf8))
        XCTAssertEqual(events.first, .terminal(lead))
        XCTAssertEqual(events.last, .begin(direction: .receive, data: zmaReceiveHeader + Data("A".utf8)))
        XCTAssertTrue(router.isTransferring)

        let raw = zmaSendHeader + Data("B".utf8)
        XCTAssertEqual(router.consume(raw), [.transfer(raw)])
        XCTAssertEqual(router.direction, .receive)
        router.reset()
        XCTAssertFalse(router.isTransferring)
        XCTAssertTrue(router.pending.isEmpty)
        XCTAssertEqual(router.consume(Data("plain".utf8)), [.terminal(Data("plain".utf8))])

        _ = router.consume(Data([0x2A, 0x2A, 0x18]))
        XCTAssertEqual(router.pending.count, 3)
        router.reset()
        XCTAssertTrue(router.pending.isEmpty)
        XCTAssertEqual(router.consume(Data("clean".utf8)), [.terminal(Data("clean".utf8))])
        XCTAssertEqual(router.consume(zmaSendHeader + Data("C".utf8)), [.begin(direction: .send, data: zmaSendHeader + Data("C".utf8))])
    }
}

// MARK: - View-level fake engine

@MainActor
final class ZModemAutoViewTests: XCTestCase {
    private func drawOffscreen(_ view: NSView) {
        let image = NSImage(size: NSSize(width: max(1, view.bounds.width), height: max(1, view.bounds.height)))
        image.lockFocus()
        view.draw(view.bounds)
        image.unlockFocus()
    }

    private func key(_ view: MXTerminalView, _ characters: String, code: UInt16 = 0) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: 0, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else {
            XCTFail("failed to create key event")
            return
        }
        view.keyDown(with: event)
    }

    func testAutoReceiveRoutesHeaderAndPayloadAcrossFeedsAndRestoresTerminal() async {
        let view = MXTerminalView(paneID: UUID())
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 240)
        let published = URL(fileURLWithPath: "/tmp/zma-published/result.bin")
        let fake = ZModemAutoFakeEngine()
        fake.finishResult = .success([published])
        let payload1 = Data("payload-1".utf8)
        let payload2 = Data("payload-2".utf8)
        let expected = zmaReceiveHeader + payload1 + payload2
        let reply = Data("ENGINE-REPLY".utf8)
        var replied = false
        fake.onWrite = { engine, _ in
            if !replied, engine.receivedData == expected {
                replied = true
                engine.push(.data(reply), .end)
            }
        }
        let directions = ZModemAutoLockedBox<[ZModemTransfer.Direction]>([])
        let dest = URL(fileURLWithPath: "/tmp/zma-receive-dir")
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { dest }
        config.pendingSendFile = { nil }
        config.makeEngine = { direction in directions.value.append(direction); return fake }
        view.zModemConfiguration = config
        var remote = Data()
        var statuses: [String] = []
        view.onInput = { remote.append($0) }
        view.onZModemStatus = { statuses.append($0) }

        view.feed(Data("banner before\r\n".utf8) + Data(zmaReceiveHeader[..<4]))
        await expectZModem { view.screen.plainText.contains("banner before") }
        XCTAssertFalse(view.isZModemTransferActive)
        XCTAssertTrue(fake.receivedData.isEmpty)
        XCTAssertFalse(view.screen.plainText.contains("**"))

        view.feed(Data(zmaReceiveHeader[4...]) + payload1)
        await expectZModem { fake.receivedData == zmaReceiveHeader + payload1 }
        XCTAssertTrue(view.isZModemTransferActive)
        XCTAssertFalse(view.screen.plainText.contains("payload-1"))
        XCTAssertEqual(view.zModemStatusText, "ZModem 正在接收…")
        XCTAssertTrue(remote.isEmpty)

        view.feed(payload2)
        await expectZModem {
            view.zModemStatusText == "ZModem 传输完成：1 个文件" && !view.isZModemTransferActive
        }
        XCTAssertEqual(fake.receivedData, expected)
        XCTAssertEqual(fake.finishCount, 1)
        XCTAssertEqual(fake.cancelCount, 0)
        XCTAssertEqual(remote, reply)
        XCTAssertEqual(view.zModemLastReceivedFiles, [published])
        XCTAssertEqual(directions.value.count, 1)
        if case .receive(let directory)? = directions.value.first {
            XCTAssertEqual(directory, dest)
        } else {
            XCTFail("expected receive direction")
        }
        XCTAssertEqual(statuses.last, "ZModem 传输完成：1 个文件")
        drawOffscreen(view)

        view.feed(Data("after-finish".utf8))
        XCTAssertTrue(view.screen.plainText.contains("after-finish"))
        XCTAssertFalse(view.screen.plainText.contains("payload"))
        XCTAssertEqual(fake.receivedData, expected)
        view.clearZModemStatus()
        XCTAssertNil(view.zModemStatusText)
    }

    func testInputDuringTakeoverGoesToEngineWhileEngineOutputReachesRemote() async {
        let view = MXTerminalView(paneID: UUID())
        let fake = ZModemAutoFakeEngine()
        fake.finishResult = .success([URL(fileURLWithPath: "/tmp/zma-input-dir/a.bin")])
        let expected = zmaReceiveHeader + Data("a".utf8)
        let reply = Data("ENGINE-REPLY".utf8)
        fake.onWrite = { engine, _ in
            if engine.receivedData == expected { engine.push(.data(reply), .end) }
        }
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-input-dir") }
        config.makeEngine = { _ in fake }
        view.zModemConfiguration = config
        var remote = Data()
        view.onInput = { remote.append($0) }

        view.feed(zmaReceiveHeader)
        await expectZModem { fake.readWaitCount > 0 }
        XCTAssertTrue(view.isZModemTransferActive)
        key(view, "a")
        await expectZModem {
            view.zModemStatusText == "ZModem 传输完成：1 个文件" && !view.isZModemTransferActive
        }
        XCTAssertEqual(fake.receivedData, expected)
        XCTAssertEqual(remote, reply)
        key(view, "b")
        XCTAssertEqual(remote, reply + Data("b".utf8))
        XCTAssertEqual(fake.receivedData, expected)
    }

    func testCancelTerminatesEngineSendsAbortRestoresFeedAndAllowsRestart() async {
        let view = MXTerminalView(paneID: UUID())
        let fake = ZModemAutoFakeEngine()
        let expected = zmaReceiveHeader + Data("some".utf8)
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-cancel-dir") }
        config.makeEngine = { _ in fake }
        view.zModemConfiguration = config
        var remote = Data()
        view.onInput = { remote.append($0) }

        view.feed(expected)
        await expectZModem { fake.receivedData == expected && fake.readWaitCount > 0 }
        view.cancelZModemTransfer()
        XCTAssertFalse(view.isZModemTransferActive)
        XCTAssertEqual(view.zModemStatusText, "ZModem 传输已取消")
        await expectZModem { fake.finishCount == 1 }
        XCTAssertGreaterThanOrEqual(fake.cancelCount, 1)
        XCTAssertEqual(remote, zmaAbort)
        view.feed(Data("after-cancel".utf8))
        XCTAssertTrue(view.screen.plainText.contains("after-cancel"))
        XCTAssertEqual(fake.receivedData, expected)

        let second = ZModemAutoFakeEngine()
        second.finishResult = .success([URL(fileURLWithPath: "/tmp/zma-cancel-dir/again.bin")])
        let expectedSecond = zmaReceiveHeader + Data("again".utf8)
        let reply = Data("SECOND".utf8)
        second.onWrite = { engine, _ in
            if engine.receivedData == expectedSecond { engine.push(.data(reply), .end) }
        }
        config.makeEngine = { _ in second }
        view.zModemConfiguration = config
        remote.removeAll()
        view.feed(expectedSecond)
        await expectZModem {
            view.zModemStatusText == "ZModem 传输完成：1 个文件" && !view.isZModemTransferActive
        }
        XCTAssertEqual(second.receivedData, expectedSecond)
        XCTAssertEqual(remote, reply)
        XCTAssertEqual(second.finishCount, 1)
    }

    func testEngineStartFailureShowsReasonRestoresFeedAndAbortsPeer() async {
        let view = MXTerminalView(paneID: UUID())
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-fail-dir") }
        config.makeEngine = { _ in throw ZModemError.missingDependency("lrzsz (brew install lrzsz)") }
        view.zModemConfiguration = config
        var remote = Data()
        view.onInput = { remote.append($0) }
        view.feed(Data("pre".utf8) + zmaReceiveHeader + Data("tail".utf8))
        await expectZModem { view.zModemStatusText?.contains("失败") == true }
        XCTAssertTrue(view.zModemStatusText?.contains("缺少依赖") == true)
        XCTAssertFalse(view.isZModemTransferActive)
        XCTAssertEqual(remote, zmaAbort)
        XCTAssertTrue(view.screen.plainText.contains("pre"))
        XCTAssertFalse(view.screen.plainText.contains("tail"))
        view.feed(Data("post".utf8))
        XCTAssertTrue(view.screen.plainText.contains("post"))
    }

    func testFinishFailureShowsReasonAndRestoresFeed() async {
        let view = MXTerminalView(paneID: UUID())
        let fake = ZModemAutoFakeEngine()
        let expected = zmaReceiveHeader + Data("x".utf8)
        fake.finishResult = .failure(ZModemError.transferFailed(1))
        fake.onWrite = { engine, _ in if engine.receivedData == expected { engine.push(.end) } }
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-finish-fail-dir") }
        config.makeEngine = { _ in fake }
        view.zModemConfiguration = config
        view.onInput = { _ in }
        view.feed(expected)
        await expectZModem {
            view.zModemStatusText?.contains("失败") == true && !view.isZModemTransferActive
        }
        XCTAssertTrue(view.zModemStatusText?.contains("状态 1") == true)
        XCTAssertEqual(fake.finishCount, 1)
        view.feed(Data("restored".utf8))
        XCTAssertTrue(view.screen.plainText.contains("restored"))
    }

    func testReadFailureCancelsEngineReportsReasonAndRestoresFeed() async {
        let view = MXTerminalView(paneID: UUID())
        let fake = ZModemAutoFakeEngine()
        let expected = zmaReceiveHeader + Data("y".utf8)
        fake.finishResult = .success([])
        fake.onWrite = { engine, _ in
            if engine.receivedData == expected { engine.push(.failure(POSIXError(.EIO))) }
        }
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-read-fail-dir") }
        config.makeEngine = { _ in fake }
        view.zModemConfiguration = config
        var remote = Data()
        view.onInput = { remote.append($0) }
        view.feed(expected)
        await expectZModem {
            view.zModemStatusText?.contains("失败") == true && !view.isZModemTransferActive
        }
        XCTAssertTrue(view.zModemStatusText?.contains("系统错误（5）") == true)
        XCTAssertGreaterThanOrEqual(fake.cancelCount, 1)
        XCTAssertEqual(fake.finishCount, 1)
        XCTAssertEqual(remote, zmaAbort)
        view.feed(Data("restored-read".utf8))
        XCTAssertTrue(view.screen.plainText.contains("restored-read"))
    }

    func testRemoteSendHeaderWithoutPendingFileCancelsWithoutLaunchingEngine() async {
        let view = MXTerminalView(paneID: UUID())
        let factoryCalls = ZModemAutoLockedBox(0)
        var config = ZModemAutoConfiguration()
        config.pendingSendFile = { nil }
        config.makeEngine = { _ in factoryCalls.value += 1; return ZModemAutoFakeEngine() }
        view.zModemConfiguration = config
        var remote = Data()
        view.onInput = { remote.append($0) }
        view.feed(Data(zmaSendHeader[..<3]))
        view.feed(Data(zmaSendHeader[3...]) + Data("ignored".utf8))
        await expectZModem {
            view.zModemStatusText == "ZModem 已取消：没有待发送文件" && !view.isZModemTransferActive
        }
        XCTAssertEqual(factoryCalls.value, 0)
        XCTAssertEqual(remote, zmaAbort)
        XCTAssertFalse(view.screen.plainText.contains("ignored"))
        view.feed(Data("normal".utf8))
        XCTAssertTrue(view.screen.plainText.contains("normal"))
    }

    func testRemoteSendHeaderWithProviderStartsSendEngineAndForwardsOutput() async {
        let view = MXTerminalView(paneID: UUID())
        let source = URL(fileURLWithPath: "/tmp/zma-local-source.bin")
        let fake = ZModemAutoFakeEngine()
        fake.finishResult = .success([])
        let expected = zmaSendHeader + Data("upload".utf8)
        let reply = Data("SEND-REPLY".utf8)
        fake.onWrite = { engine, _ in
            if engine.receivedData == expected { engine.push(.data(reply), .end) }
        }
        let directions = ZModemAutoLockedBox<[ZModemTransfer.Direction]>([])
        var config = ZModemAutoConfiguration()
        config.pendingSendFile = { source }
        config.makeEngine = { direction in directions.value.append(direction); return fake }
        view.zModemConfiguration = config
        var remote = Data()
        view.onInput = { remote.append($0) }
        view.feed(Data("prompt$ ".utf8) + zmaSendHeader + Data("upload".utf8))
        await expectZModem {
            view.zModemStatusText == "ZModem 发送完成" && !view.isZModemTransferActive
        }
        XCTAssertEqual(fake.receivedData, expected)
        XCTAssertEqual(remote, reply)
        XCTAssertTrue(view.zModemLastReceivedFiles.isEmpty)
        XCTAssertEqual(directions.value.count, 1)
        if case .send(let url)? = directions.value.first {
            XCTAssertEqual(url, source)
        } else {
            XCTFail("expected send direction")
        }
        XCTAssertTrue(view.screen.plainText.contains("prompt$"))
        view.feed(Data("prompt-after".utf8))
        XCTAssertTrue(view.screen.plainText.contains("prompt-after"))
    }

    func testRemovingPaneCancelsActiveEngine() async {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let view = MXTerminalView(paneID: UUID())
        host.addSubview(view)
        let fake = ZModemAutoFakeEngine()
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-remove-dir") }
        config.makeEngine = { _ in fake }
        view.zModemConfiguration = config
        view.onInput = { _ in }
        let expected = zmaReceiveHeader + Data("hold".utf8)
        view.feed(expected)
        await expectZModem { fake.receivedData == expected && fake.readWaitCount > 0 }
        view.removeFromSuperview()
        XCTAssertFalse(view.isZModemTransferActive)
        await expectZModem { fake.finishCount == 1 }
        XCTAssertGreaterThanOrEqual(fake.cancelCount, 1)
    }

    @MainActor
    func testDeinitCancelsActiveEngine() {
        let fake = ZModemAutoFakeEngine()
        weak var weakView: MXTerminalView?
        autoreleasepool {
            var view: MXTerminalView? = MXTerminalView(paneID: UUID())
            weakView = view
            var config = ZModemAutoConfiguration()
            config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-deinit-dir") }
            config.makeEngine = { _ in fake }
            view?.zModemConfiguration = config
            view?.onInput = { _ in }
            let expected = zmaReceiveHeader + Data("hold".utf8)
            view?.feed(expected)
            XCTAssertTrue(waitForZModemSync { fake.receivedData == expected && fake.readWaitCount > 0 })
            view = nil
        }
        XCTAssertTrue(waitForZModemSync { weakView == nil })
        XCTAssertTrue(waitForZModemSync { fake.finishCount == 1 })
        XCTAssertGreaterThanOrEqual(fake.cancelCount, 1)
    }
}

// MARK: - Real lrzsz, gated by LRZSZ_TEST_BIN (local pipes only)

@MainActor
final class ZModemAutoRealTests: XCTestCase {
    private func realTools() throws -> [URL] {
        guard let bin = ProcessInfo.processInfo.environment["LRZSZ_TEST_BIN"], !bin.isEmpty else {
            throw XCTSkip("设置 LRZSZ_TEST_BIN 后运行真实 lrzsz 自动接管测试")
        }
        return [URL(fileURLWithPath: bin)]
    }

    private func makePayload(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0) })
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zma-real-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    func testRealLrzszAutoReceiveAndCollisionProtection() async throws {
        let tools = try realTools()
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        let dest = root.appendingPathComponent("dest")
        try fm.createDirectory(at: src, withIntermediateDirectories: false)
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        let source = src.appendingPathComponent("auto-receive.bin")
        let target = dest.appendingPathComponent(source.lastPathComponent)
        let data = makePayload(300_000)
        try data.write(to: source)

        func runReceive() async throws -> (view: MXTerminalView, remoteResult: Result<[URL], Error>, readError: Error?) {
            let remote = try ZModemTransfer(.send(source), tools: tools)
            let view = MXTerminalView(paneID: UUID())
            let writer = DispatchQueue(label: "macxterm.tests.zma.receive.writer")
            let readError = ZModemAutoLockedBox<Error?>(nil)
            view.onInput = { chunk in
                writer.async { try? remote.writeFromPeer(chunk) }
            }
            var config = ZModemAutoConfiguration()
            config.receiveDirectory = { dest }
            config.pendingSendFile = { nil }
            config.makeEngine = { try ZModemTransfer($0, tools: tools) }
            view.zModemConfiguration = config
            let remoteDone = DispatchGroup()
            remoteDone.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { remoteDone.leave() }
                do {
                    while let chunk = try remote.readForPeer() {
                        DispatchQueue.main.async { view.feed(chunk) }
                    }
                } catch {
                    readError.value = error
                }
            }
            let completed = await waitForZModem(timeout: 20) {
                view.zModemStatusText?.hasPrefix("ZModem 传输") == true && !view.isZModemTransferActive
            }
            if !completed { view.cancelZModemTransfer(); remote.cancel() }
            writer.sync {}
            await withCheckedContinuation { continuation in
                remoteDone.notify(queue: .main) { continuation.resume() }
            }
            let remoteResult: Result<[URL], Error> = completed ? Result { try remote.finish() } : .failure(ZModemError.transferFailed(-1))
            if !completed { _ = try? remote.finish() }
            return (view, remoteResult, readError.value)
        }

        let first = try await runReceive()
        XCTAssertEqual(first.view.zModemStatusText, "ZModem 传输完成：1 个文件")
        XCTAssertNil(first.readError)
        XCTAssertEqual(first.view.zModemLastReceivedFiles, [target])
        XCTAssertEqual(try Data(contentsOf: target), data)
        if case .success(let remoteFiles) = first.remoteResult {
            XCTAssertEqual(remoteFiles, [])
        } else {
            XCTFail("remote sz did not finish cleanly")
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path), [target.lastPathComponent])

        let second = try await runReceive()
        XCTAssertEqual(second.view.zModemStatusText, "ZModem 传输失败：目标目录已有同名文件，未覆盖")
        XCTAssertNil(second.readError)
        XCTAssertTrue(second.view.zModemLastReceivedFiles.isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path), [target.lastPathComponent])
        XCTAssertNoThrow(try second.remoteResult.get())
    }

    func testRealLrzszAutoSendWithInjectedPendingFile() async throws {
        let tools = try realTools()
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        let dest = root.appendingPathComponent("dest")
        try fm.createDirectory(at: src, withIntermediateDirectories: false)
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        let source = src.appendingPathComponent("auto-send.bin")
        let target = dest.appendingPathComponent(source.lastPathComponent)
        let data = makePayload(180_000)
        try data.write(to: source)

        let remote = try ZModemTransfer(.receive(into: dest), tools: tools)
        let view = MXTerminalView(paneID: UUID())
        let writer = DispatchQueue(label: "macxterm.tests.zma.send.writer")
        let readError = ZModemAutoLockedBox<Error?>(nil)
        view.onInput = { chunk in
            writer.async { try? remote.writeFromPeer(chunk) }
        }
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { dest }
        config.pendingSendFile = { source }
        config.makeEngine = { try ZModemTransfer($0, tools: tools) }
        view.zModemConfiguration = config
        let remoteDone = DispatchGroup()
        remoteDone.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { remoteDone.leave() }
            do {
                while let chunk = try remote.readForPeer() {
                    DispatchQueue.main.async { view.feed(chunk) }
                }
            } catch {
                readError.value = error
            }
        }
        let completed = await waitForZModem(timeout: 20) {
            view.zModemStatusText == "ZModem 发送完成" && !view.isZModemTransferActive
        }
        if !completed { view.cancelZModemTransfer(); remote.cancel() }
        writer.sync {}
        await withCheckedContinuation { continuation in
            remoteDone.notify(queue: .main) { continuation.resume() }
        }
        XCTAssertTrue(completed, "send did not complete: \(view.zModemStatusText ?? "nil")")
        XCTAssertNil(readError.value)
        if completed {
            XCTAssertEqual(try remote.finish(), [target])
        } else {
            _ = try? remote.finish()
        }
        XCTAssertTrue(view.zModemLastReceivedFiles.isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path), [target.lastPathComponent])
    }
}
