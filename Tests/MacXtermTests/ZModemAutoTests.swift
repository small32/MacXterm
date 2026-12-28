import AppKit
import XCTest
@testable import MacXterm

private let zmaReceiveHeader = Data([0x2A, 0x2A, 0x18, 0x42, 0x30, 0x30])
private let zmaSendHeader = Data([0x2A, 0x2A, 0x18, 0x42, 0x30, 0x31])
private let zmaAbort = Data(repeating: 0x18, count: 10)
// 真实 lrzsz 0.13.1 抓包得到的成功收尾：ZFIN 十六进制帧 + 0x8a 换行，随后 OO over-and-out。
private let zmaRealZFIN = Data([0x2A, 0x2A, 0x18, 0x42, 0x30, 0x38, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x32, 0x32, 0x64, 0x0D, 0x8A])
private let zmaRealOO = Data([0x4F, 0x4F])
// lrzsz 取消/中断时双向发出的清理序列：10 个 CAN(0x18) 后跟 10 个退格(0x08)。
private let zmaRealAbortCleanup = Data(repeating: 0x18, count: 10) + Data(repeating: 0x08, count: 10)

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

    // MARK: - Tail window (pure state machine)

    private func tailChunks(_ data: Data, byteByByte: Bool) -> [Data] {
        if byteByByte { return data.map { Data([$0]) } }
        var seed: UInt64 = 0xC0FF_EE12_3456_789A
        var chunks: [Data] = []
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let size = Int((seed >> 33) % 9) + 1
            let end = min(bytes.count, offset + size)
            chunks.append(Data(bytes[offset..<end]))
            offset = end
        }
        return chunks
    }

    private func consumeTail(_ router: inout ZModemStreamRouter, _ chunks: [Data], at now: TimeInterval) -> Routed {
        var result = Routed()
        for chunk in chunks {
            for event in router.consume(chunk, at: now) {
                switch event {
                case .terminal(let data): result.terminal.append(data)
                case .begin(let direction, let data): result.begins.append((direction, data))
                case .transfer(let data): result.transfers.append(data)
                }
            }
        }
        return result
    }

    func testTailWindowFiltersRealZFINAndOverAndOutAcrossChunkings() {
        let timing = ZModemTailTiming(quietInterval: 0.6, maximumWindow: 1.5)
        let tail = zmaRealZFIN + zmaRealOO
        for byteByByte in [true, false] {
            for _ in 0..<40 {
                var router = ZModemStreamRouter()
                router.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
                let routed = consumeTail(&router, tailChunks(tail, byteByByte: byteByByte), at: 100.2)
                XCTAssertTrue(routed.terminal.isEmpty, "tail must not render: \(routed.terminal.debugDescription)")
                XCTAssertTrue(routed.begins.isEmpty && routed.transfers.isEmpty)
                XCTAssertTrue(router.isFilteringTail)
                XCTAssertTrue(router.expireTail(at: 100.85).isEmpty)
                XCTAssertFalse(router.isFilteringTail)
                // 窗口结束后普通输出正常回到终端。
                XCTAssertEqual(router.consume(Data("plain".utf8), at: 100.9), [.terminal(Data("plain".utf8))])
            }
        }
    }

    func testTailWindowKeepsOrdinaryStarsOverAndOutText() {
        let timing = ZModemTailTiming(quietInterval: 0.6, maximumWindow: 1.5)
        let samples = ["**\n", "OO\n", "OOPS\n", "OO  file\n", "ls ** OO\r\n", "*** ready\r\n", "echo OO\r\n"]
        for text in samples {
            var router = ZModemStreamRouter()
            router.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
            var routed = consumeTail(&router, [Data(text.utf8)], at: 100.1)
            XCTAssertEqual(routed.terminal, Data(text.utf8), "ordinary text \(text.debugDescription) must show")
            XCTAssertFalse(router.isFilteringTail, "ordinary output ends window for \(text.debugDescription)")
            // 换行后继续输出的尾随 ** 也不受尾包窗口影响。
            routed = consumeTail(&router, [Data("more **\r\n".utf8)], at: 100.2)
            XCTAssertEqual(routed.terminal, Data("more **\r\n".utf8))
        }
    }

    func testTailWindowOnlySwallowsStandaloneOverAndOutWhenProtocolContextAllows() {
        let timing = ZModemTailTiming(quietInterval: 0.6, maximumWindow: 1.5)
        for context in [ZModemTailContext.sendCompleted, .receiveInterrupted, .sendInterrupted] {
            var router = ZModemStreamRouter()
            router.beginTailFilter(at: 100, timing: timing, context: context)
            let routed = consumeTail(&router, [zmaRealOO], at: 100.1)
            XCTAssertEqual(routed.terminal, zmaRealOO, "ordinary OO after \(context) must not be swallowed")
            XCTAssertFalse(router.isFilteringTail)
        }
        // 完成接收后孤立 OO 在静默到期时作为迟到 over-and-out 吞掉。
        var completed = ZModemStreamRouter()
        completed.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
        XCTAssertTrue(consumeTail(&completed, [zmaRealOO], at: 100.1).terminal.isEmpty)
        XCTAssertTrue(completed.isFilteringTail)
        XCTAssertTrue(completed.expireTail(at: 100.8).isEmpty)
        XCTAssertFalse(completed.isFilteringTail)
        // OO 后紧跟普通提示符：暂存至静默到期，只放行提示符，不泄漏 OO。
        var prompt = ZModemStreamRouter()
        prompt.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
        XCTAssertTrue(consumeTail(&prompt, [zmaRealOO], at: 100.1).terminal.isEmpty)
        XCTAssertTrue(consumeTail(&prompt, [Data("user@host$ ".utf8)], at: 100.2).terminal.isEmpty)
        let expired = prompt.expireTail(at: 100.8)
        XCTAssertEqual(expired, [.terminal(Data("user@host$ ".utf8))])
        XCTAssertFalse(prompt.isFilteringTail)
        // OO 后紧跟 ANSI 提示符控制序列时立即结束并放行提示符。
        var colored = ZModemStreamRouter()
        colored.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
        let coloredPrompt = Data([0x1B, 0x5B, 0x33, 0x32, 0x6D]) + Data("$ ".utf8)
        let coloredOut = consumeTail(&colored, [zmaRealOO + coloredPrompt], at: 100.1)
        XCTAssertEqual(coloredOut.terminal, coloredPrompt)
        XCTAssertFalse(colored.isFilteringTail)
    }

    func testTailWindowKeepsUnterminatedOrdinaryTextStartingWithOverAndOut() {
        let timing = ZModemTailTiming(quietInterval: 0.6, maximumWindow: 1.5)
        for chunks in [[Data("OOPS".utf8)], [Data("OO".utf8), Data("PS".utf8)], [Data("OOPS ".utf8)]] {
            var router = ZModemStreamRouter()
            router.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
            var routed = Routed()
            for chunk in chunks {
                for event in router.consume(chunk, at: 100.1) {
                    switch event {
                    case .terminal(let data): routed.terminal.append(data)
                    case .begin(let direction, let data): routed.begins.append((direction, data))
                    case .transfer(let data): routed.transfers.append(data)
                    }
                }
            }
            for event in router.expireTail(at: 100.8) {
                if case .terminal(let data) = event { routed.terminal.append(data) } else { XCTFail("到期只能放行普通终端文本") }
            }
            XCTAssertEqual(routed.terminal, Data(chunks.reduce(into: Data()) { $0.append($1) }), "普通正文不能被吞 OO")
            XCTAssertFalse(router.isFilteringTail)
        }
        // 仍然只在确实像提示符时才剥离孤立 OO 尾包。
        var prompt = ZModemStreamRouter()
        prompt.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
        XCTAssertTrue(consumeTail(&prompt, [Data("OOuser@host$ ".utf8)], at: 100.1).terminal.isEmpty)
        XCTAssertEqual(prompt.expireTail(at: 100.8), [.terminal(Data("user@host$ ".utf8))])
    }

    func testTailWindowSwallowsAbortCleanupButKeepsOrdinaryBackspaceAndShortCAN() {
        let timing = ZModemTailTiming(quietInterval: 0.6, maximumWindow: 1.5)
        for byteByByte in [true, false] {
            var router = ZModemStreamRouter()
            router.beginTailFilter(at: 100, timing: timing, context: .receiveInterrupted)
            let routed = consumeTail(&router, tailChunks(zmaRealAbortCleanup, byteByByte: byteByByte), at: 100.2)
            XCTAssertTrue(routed.terminal.isEmpty, "abort cleanup filtered: \(routed.terminal.debugDescription)")
            XCTAssertTrue(router.isFilteringTail)
            let after = consumeTail(&router, [Data("shell$ ".utf8)], at: 100.3)
            XCTAssertEqual(after.terminal, Data("shell$ ".utf8))
            XCTAssertFalse(router.isFilteringTail)
        }
        for ordinary in [Data([0x08]) + Data("x".utf8), Data([0x18, 0x18]) + Data("y".utf8)] {
            var router = ZModemStreamRouter()
            router.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
            let routed = consumeTail(&router, [ordinary], at: 100.1)
            XCTAssertEqual(routed.terminal, ordinary)
            XCTAssertFalse(router.isFilteringTail)
        }
    }

    func testTailWindowNewGuideHeaderStartsNewSessionAndOtherFramesAreFiltered() {
        let timing = ZModemTailTiming(quietInterval: 0.6, maximumWindow: 1.5)
        for (header, direction) in [(zmaReceiveHeader, ZModemDirection.receive), (zmaSendHeader, .send)] {
            var router = ZModemStreamRouter()
            router.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
            XCTAssertTrue(consumeTail(&router, [zmaRealZFIN + zmaRealOO], at: 100.1).terminal.isEmpty)
            let body = Data("new-session-body".utf8)
            let split = 3
            let first = consumeTail(&router, [Data(header.prefix(split))], at: 100.2)
            XCTAssertTrue(first.terminal.isEmpty && first.begins.isEmpty)
            let second = consumeTail(&router, [Data(header.dropFirst(split)) + body], at: 100.25)
            XCTAssertEqual(second.begins.count, 1)
            XCTAssertEqual(second.begins.first?.direction, direction)
            XCTAssertEqual(second.begins.first?.data, header + body)
            XCTAssertTrue(router.isTransferring && !router.isFilteringTail)
            let raw = zmaSendHeader + Data("raw".utf8)
            XCTAssertEqual(router.consume(raw), [.transfer(raw)])
        }
        // 其他完整十六进制控制帧（例如 ZACK 03）同样在尾包窗口内被吞掉；畸形帧原文放行。
        let zack = Data("**".utf8) + Data([0x18, 0x42]) + Data("03000400003212".utf8) + Data([0x0D, 0x0A, 0x8A])
        var ackRouter = ZModemStreamRouter()
        ackRouter.beginTailFilter(at: 100, timing: timing, context: .sendInterrupted)
        XCTAssertTrue(consumeTail(&ackRouter, [zack + Data("next".utf8)], at: 100.1).terminal == Data("next".utf8))
        for text in ["**hello\r\n", "**0xx\r\n", "**\u{18}Bzz\r\n", "**\u{18}B08ZZZ\r\n", "OOPS\r\n"] {
            var router = ZModemStreamRouter()
            router.beginTailFilter(at: 100, timing: timing, context: .receiveInterrupted)
            let routed = consumeTail(&router, [Data(text.utf8)], at: 100.1)
            XCTAssertEqual(routed.terminal, Data(text.utf8), "malformed frame \(text.debugDescription) must pass through")
            XCTAssertFalse(router.isFilteringTail)
        }
    }

    func testTailWindowSupportsBareZFINAndBinaryZFIN() {
        let timing = ZModemTailTiming(quietInterval: 0.6, maximumWindow: 1.5)
        var bare = ZModemStreamRouter()
        bare.beginTailFilter(at: 100, timing: timing, context: .receiveInterrupted)
        let bareTail = Data("**0800000000022d\r\n".utf8) + zmaRealOO + Data("prompt$ ".utf8)
        XCTAssertEqual(consumeTail(&bare, tailChunks(bareTail, byteByByte: true), at: 100.2).terminal, Data("prompt$ ".utf8))
        var binary = ZModemStreamRouter()
        binary.beginTailFilter(at: 100, timing: timing, context: .receiveInterrupted)
        let zbin = Data([0x2A, 0x2A, 0x18, 0x41, 0x08, 0x12, 0x34]) + Data("ok".utf8)
        XCTAssertEqual(consumeTail(&binary, [zbin], at: 100.1).terminal, Data("ok".utf8))
        var incomplete = ZModemStreamRouter()
        incomplete.beginTailFilter(at: 100, timing: timing, context: .receiveInterrupted)
        XCTAssertEqual(consumeTail(&incomplete, [Data([0x2A, 0x2A, 0x18, 0x41, 0x08])], at: 100.1).terminal, Data())
        let flushed = incomplete.expireTail(at: 100.7)
        XCTAssertEqual(flushed, [.terminal(Data([0x2A, 0x2A, 0x18, 0x41, 0x08]))])
        XCTAssertFalse(incomplete.isFilteringTail)
    }

    func testTailWindowQuietAndMaximumTimingAndTimeoutFlush() {
        let timing = ZModemTailTiming(quietInterval: 0.6, maximumWindow: 1.5)
        var quiet = ZModemStreamRouter()
        quiet.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
        _ = consumeTail(&quiet, [zmaRealZFIN], at: 100.1)
        XCTAssertEqual(quiet.expireTail(at: 100.69), [])
        XCTAssertTrue(quiet.isFilteringTail)
        XCTAssertTrue(quiet.expireTail(at: 100.7).isEmpty)
        XCTAssertFalse(quiet.isFilteringTail)
        XCTAssertNil(quiet.tailDeadline)

        var maximum = ZModemStreamRouter()
        maximum.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
        XCTAssertTrue(consumeTail(&maximum, [zmaRealZFIN], at: 101.0).terminal.isEmpty)
        XCTAssertEqual(maximum.expireTail(at: 101.49), [])
        XCTAssertTrue(maximum.isFilteringTail)
        XCTAssertTrue(maximum.expireTail(at: 101.5).isEmpty)
        XCTAssertFalse(maximum.isFilteringTail)

        var ambiguous = ZModemStreamRouter()
        ambiguous.beginTailFilter(at: 100, timing: timing, context: .receiveCompleted)
        XCTAssertTrue(consumeTail(&ambiguous, [Data("**".utf8)], at: 100.1).terminal.isEmpty)
        XCTAssertEqual(ambiguous.expireTail(at: 100.7), [.terminal(Data("**".utf8))])
        XCTAssertFalse(ambiguous.isFilteringTail)
        // 过期后原始尾随星号直接放行，不会被空闲态引导头缓存吞掉。
        XCTAssertEqual(ambiguous.consume(Data("plain".utf8), at: 100.8), [.terminal(Data("plain".utf8))])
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
        XCTAssertTrue(view.zModemStatusText?.hasPrefix("ZModem 正在接收…") == true)
        XCTAssertTrue(remote.isEmpty)

        view.feed(payload2)
        await expectZModem {
            view.zModemStatusText?.hasPrefix("ZModem 接收完成：") == true && !view.isZModemTransferActive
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
        XCTAssertEqual(statuses.last, "ZModem 接收完成：\(published.lastPathComponent)")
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
            view.zModemStatusText?.hasPrefix("ZModem 接收完成：") == true && !view.isZModemTransferActive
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
            view.zModemStatusText?.hasPrefix("ZModem 接收完成：") == true && !view.isZModemTransferActive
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
            view.zModemStatusText?.hasPrefix("ZModem 发送完成") == true && !view.isZModemTransferActive
        }
        XCTAssertEqual(fake.receivedData, expected)
        XCTAssertEqual(remote, reply)
        XCTAssertTrue(view.zModemLastReceivedFiles.isEmpty)
        XCTAssertEqual(view.zModemBytesSent, reply.count)
        XCTAssertEqual(view.zModemBytesReceived, expected.count)
        XCTAssertEqual(view.zModemProgressText, "zma-local-source.bin · 已发送 \(reply.count) 字节")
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

    // MARK: - Tail window / progress / transport loss hooks

    func testCompletedTransferFiltersLateZINFramesThenRestoresOrdinaryOutputAndRestarts() async {
        let view = MXTerminalView(paneID: UUID())
        let published = URL(fileURLWithPath: "/tmp/zma-tail/result.bin")
        let first = ZModemAutoFakeEngine(); first.finishResult = .success([published])
        let expected = zmaReceiveHeader + Data("payload".utf8)
        let reply = Data("REPLY".utf8)
        first.onWrite = { engine, _ in if engine.receivedData == expected { engine.push(.data(reply), .end) } }
        let second = ZModemAutoFakeEngine(); second.finishResult = .success([published])
        let expectedSecond = zmaReceiveHeader + Data("again".utf8)
        second.onWrite = { engine, _ in if engine.receivedData == expectedSecond { engine.push(.end) } }
        let engines = ZModemAutoLockedBox<[ZModemAutoFakeEngine]>([first, second])
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-tail") }
        config.progressInterval = 0.01
        config.makeEngine = { _ in engines.value.removeFirst() }
        view.zModemConfiguration = config
        var remote = Data(); view.onInput = { remote.append($0) }

        view.feed(expected)
        await expectZModem { view.zModemStatusText?.hasPrefix("ZModem 接收完成：") == true && !view.isZModemTransferActive }
        XCTAssertTrue(view.isZModemTailFiltering)
        XCTAssertEqual(view.zModemBytesReceived, expected.count)
        XCTAssertEqual(view.zModemBytesSent, reply.count)

        // 远端迟到/重传的真实 ZFIN+OO 逐字节到达：既不能污染 TermScreen，也不能终止过滤窗。
        for byte in zmaRealZFIN + zmaRealOO { view.feed(Data([byte])) }
        XCTAssertTrue(view.screen.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(view.isZModemTailFiltering)
        view.feed(Data("after-tail\r\n".utf8))
        XCTAssertTrue(view.screen.plainText.contains("after-tail"))
        XCTAssertFalse(view.screen.plainText.contains("0000000000022d"))
        XCTAssertFalse(view.isZModemTailFiltering)

        // 窗口内出现新的合法引导头可正常开始下一轮传输。
        view.feed(expectedSecond)
        await expectZModem { view.zModemStatusText?.hasPrefix("ZModem 接收完成：") == true && !view.isZModemTransferActive }
        XCTAssertEqual(second.receivedData, expectedSecond)
        XCTAssertEqual(first.receivedData, expected)
    }

    func testFailedAndCancelledTransfersAlsoFilterLateTail() async {
        let failedView = MXTerminalView(paneID: UUID())
        let failing = ZModemAutoFakeEngine()
        failing.finishResult = .failure(ZModemError.transferFailed(1))
        let expectedFailure = zmaReceiveHeader + Data("x".utf8)
        failing.onWrite = { engine, _ in if engine.receivedData == expectedFailure { engine.push(.end) } }
        var failConfig = ZModemAutoConfiguration()
        failConfig.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-tail-fail") }
        failConfig.makeEngine = { _ in failing }
        failedView.zModemConfiguration = failConfig
        failedView.onInput = { _ in }
        failedView.feed(expectedFailure)
        await expectZModem { failedView.zModemStatusText?.contains("失败") == true && !failedView.isZModemTransferActive }
        failedView.feed(zmaRealZFIN + zmaRealOO)
        XCTAssertTrue(failedView.screen.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(failedView.isZModemTailFiltering)
        failedView.feed(Data("prompt-fail$ ".utf8))
        XCTAssertEqual(failedView.screen.plainText.trimmingCharacters(in: .whitespacesAndNewlines), "prompt-fail$")

        let cancelledView = MXTerminalView(paneID: UUID())
        let blocked = ZModemAutoFakeEngine()
        let expectedCancel = zmaReceiveHeader + Data("some".utf8)
        var cancelConfig = ZModemAutoConfiguration()
        cancelConfig.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-tail-cancel") }
        cancelConfig.makeEngine = { _ in blocked }
        cancelledView.zModemConfiguration = cancelConfig
        var remote = Data(); cancelledView.onInput = { remote.append($0) }
        cancelledView.feed(expectedCancel)
        await expectZModem { blocked.receivedData == expectedCancel && blocked.readWaitCount > 0 }
        cancelledView.cancelZModemTransfer()
        XCTAssertEqual(remote, zmaAbort)
        XCTAssertTrue(cancelledView.isZModemTailFiltering)
        cancelledView.feed(zmaRealAbortCleanup + zmaRealZFIN + zmaRealOO)
        XCTAssertTrue(cancelledView.screen.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        cancelledView.feed(Data("prompt-cancel$ ".utf8))
        XCTAssertEqual(cancelledView.screen.plainText.trimmingCharacters(in: .whitespacesAndNewlines), "prompt-cancel$")
        await expectZModem { blocked.finishCount == 1 }
    }

    func testProgressReportsBytesStatusAndFinalResult() async {
        let view = MXTerminalView(paneID: UUID())
        let fake = ZModemAutoFakeEngine()
        fake.finishResult = .success([URL(fileURLWithPath: "/tmp/zma-progress/out.bin")])
        let expected = zmaReceiveHeader + Data("payload".utf8)
        let reply = Data("ENGINE-REPLY".utf8)
        fake.onWrite = { engine, _ in if engine.receivedData == expected { engine.push(.data(reply), .end) } }
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-progress") }
        config.progressInterval = 0.01
        config.makeEngine = { _ in fake }
        view.zModemConfiguration = config
        var remote = Data(); var statuses: [String] = []
        view.onInput = { remote.append($0) }
        view.onZModemStatus = { statuses.append($0) }
        view.feed(expected)
        await expectZModem { view.zModemStatusText?.hasPrefix("ZModem 接收完成：") == true && !view.isZModemTransferActive }
        XCTAssertEqual(view.zModemBytesReceived, expected.count)
        XCTAssertEqual(view.zModemBytesSent, reply.count)
        XCTAssertTrue(statuses.contains { $0.hasPrefix("ZModem 正在接收…") && $0.contains("已接收") })
        XCTAssertEqual(statuses.last, "ZModem 接收完成：out.bin")
        XCTAssertEqual(remote, reply)
        view.clearZModemStatus()
        XCTAssertNil(view.zModemStatusText)
        XCTAssertNil(view.zModemProgressText)
    }

    func testSessionProgressIsThrottledAndFinalSnapshotPrecedesCompletion() async {
        let fake = ZModemAutoFakeEngine()
        fake.finishResult = .success([])
        let expected = zmaReceiveHeader + Data("seed".utf8)
        let replyChunks = (0..<200).map { Data([UInt8(truncatingIfNeeded: $0)]) }
        fake.onWrite = { engine, _ in
            guard engine.receivedData == expected else { return }
            for chunk in replyChunks { engine.push(.data(chunk)) }
            engine.push(.end)
        }
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-throttle") }
        config.makeEngine = { _ in fake }
        config.progressInterval = 0.2
        let snapshots = ZModemAutoLockedBox<[ZModemProgress]>([])
        let completed = ZModemAutoLockedBox(false)
        let result = ZModemAutoLockedBox<ZModemAutoOutcome?>(nil)
        let session = ZModemAutoSession(
            direction: .receive,
            configuration: config,
            onOutput: { _ in },
            onCompletion: { outcome in result.value = outcome; completed.value = true },
            onProgress: { snapshots.value.append($0) }
        )
        session.enqueueFromPeer(expected)
        session.start()
        await expectZModem { completed.value }
        XCTAssertEqual(result.value, .completed(files: []))
        XCTAssertEqual(snapshots.value.last, ZModemProgress(bytesSentToPeer: replyChunks.reduce(0) { $0 + $1.count },
                                                           bytesReceivedFromPeer: expected.count))
        XCTAssertGreaterThanOrEqual(snapshots.value.count, 1)
        XCTAssertLessThanOrEqual(snapshots.value.count, 10, "200 个读块应按间隔合并为主线程的低频进度")
    }

    func testTransportLossWaitsGraceThenSendsAbortCancelsEngineAndFiltersTail() async {
        let view = MXTerminalView(paneID: UUID())
        let fake = ZModemAutoFakeEngine()
        let expected = zmaReceiveHeader + Data("hold".utf8)
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-loss") }
        config.makeEngine = { _ in fake }
        view.zModemConfiguration = config
        var remote = Data(); view.onInput = { remote.append($0) }
        view.feed(expected)
        await expectZModem { fake.receivedData == expected && fake.readWaitCount > 0 }
        view.handleZModemTransportLoss(reason: "SSH 会话已退出", grace: 0.06)
        XCTAssertTrue(view.isZModemTransferActive, "grace 内不应立即取消仍在排空的会话")
        XCTAssertTrue(remote.isEmpty)
        await expectZModem { !view.isZModemTransferActive }
        XCTAssertEqual(view.zModemStatusText, "ZModem 已取消：SSH 会话已退出")
        XCTAssertEqual(remote, zmaAbort)
        await expectZModem { fake.finishCount == 1 }
        XCTAssertGreaterThanOrEqual(fake.cancelCount, 1)
        XCTAssertTrue(view.isZModemTailFiltering)
        view.feed(zmaRealZFIN + zmaRealOO)
        XCTAssertFalse(view.screen.plainText.contains("**"))
        XCTAssertFalse(view.screen.plainText.contains("OO"))
        view.feed(Data("prompt$ ".utf8))
        XCTAssertEqual(view.screen.plainText.trimmingCharacters(in: .whitespacesAndNewlines), "prompt$")
    }

    func testTransportLossGraceDoesNotCancelNaturallyCompletingTransfer() async {
        let view = MXTerminalView(paneID: UUID())
        let fake = ZModemAutoFakeEngine()
        fake.finishResult = .success([URL(fileURLWithPath: "/tmp/zma-grace/ok.bin")])
        let expected = zmaReceiveHeader + Data("fast".utf8)
        let reply = Data("R".utf8)
        fake.onWrite = { engine, _ in if engine.receivedData == expected { engine.push(.data(reply), .end) } }
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-grace") }
        config.makeEngine = { _ in fake }
        view.zModemConfiguration = config
        var remote = Data(); view.onInput = { remote.append($0) }
        view.feed(expected)
        await expectZModem { fake.receivedData == expected }
        view.handleZModemTransportLoss(reason: "SSH 会话已退出", grace: 0.15)
        await expectZModem { view.zModemStatusText?.hasPrefix("ZModem 接收完成：") == true && !view.isZModemTransferActive }
        XCTAssertEqual(fake.cancelCount, 0)
        XCTAssertEqual(remote, reply)
        XCTAssertEqual(view.zModemLastReceivedFiles, [URL(fileURLWithPath: "/tmp/zma-grace/ok.bin")])
    }

    func testTeardownAttemptsAbortWhenChannelAvailable() async {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let view = MXTerminalView(paneID: UUID())
        host.addSubview(view)
        let fake = ZModemAutoFakeEngine()
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { URL(fileURLWithPath: "/tmp/zma-teardown") }
        config.makeEngine = { _ in fake }
        view.zModemConfiguration = config
        var remote = Data(); view.onInput = { remote.append($0) }
        let expected = zmaReceiveHeader + Data("hold".utf8)
        view.feed(expected)
        await expectZModem { fake.receivedData == expected }
        view.removeFromSuperview()
        XCTAssertEqual(remote, zmaAbort)
        await expectZModem { fake.finishCount == 1 }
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
                (view.zModemStatusText?.hasPrefix("ZModem 接收完成") == true || view.zModemStatusText?.hasPrefix("ZModem 传输失败") == true)
                    && !view.isZModemTransferActive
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
        XCTAssertEqual(first.view.zModemStatusText, "ZModem 接收完成：\(target.lastPathComponent)")
        XCTAssertNil(first.readError)
        XCTAssertEqual(first.view.zModemLastReceivedFiles, [target])
        XCTAssertEqual(try Data(contentsOf: target), data)
        if case .success(let remoteFiles) = first.remoteResult {
            XCTAssertEqual(remoteFiles, [])
        } else {
            XCTFail("remote sz did not finish cleanly")
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path), [target.lastPathComponent])
        XCTAssertGreaterThan(first.view.zModemBytesReceived, data.count)
        XCTAssertTrue(first.view.zModemProgressText?.contains("已接收") == true)
        // 成功结束后窗口内重放真实抓包的 ZFIN+OO 与随后 shell 提示符：只显示提示符。
        first.view.feed(zmaRealZFIN + zmaRealOO + Data("late-prompt$ ".utf8))
        XCTAssertTrue(first.view.screen.plainText.contains("late-prompt$"))
        XCTAssertFalse(first.view.screen.plainText.contains("0000000000022d"))
        // 上一轮真实接收后视图可能仍显示此前触发的 ZModem 尾部内容；这里只核对不含 ZFIN 的十六进制残片，不误判普通终端里的 OO 文本。
        XCTAssertFalse(first.view.screen.plainText.contains("0000000000022d"))

        let second = try await runReceive()
        XCTAssertEqual(second.view.zModemStatusText, "ZModem 传输失败：目标目录已有同名文件，未覆盖")
        XCTAssertNil(second.readError)
        XCTAssertTrue(second.view.zModemLastReceivedFiles.isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path), [target.lastPathComponent])
        XCTAssertNoThrow(try second.remoteResult.get())
        // 同名保护失败后同样进入尾包窗口：迟到尾包不渲染，普通输出恢复。
        second.view.feed(zmaRealZFIN + zmaRealOO + Data("prompt-after-fail$ ".utf8))
        XCTAssertTrue(second.view.screen.plainText.contains("prompt-after-fail$"))
        XCTAssertFalse(second.view.screen.plainText.contains("0000000000022d"))
        XCTAssertFalse(second.view.screen.plainText.contains("OO"))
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
            view.zModemStatusText?.hasPrefix("ZModem 发送完成") == true && !view.isZModemTransferActive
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
        XCTAssertGreaterThan(view.zModemBytesSent, data.count)
        XCTAssertGreaterThan(view.zModemBytesReceived, 0)
        XCTAssertTrue(view.zModemProgressText?.contains("已发送") == true)
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path), [target.lastPathComponent])
    }

    func testRealLrzszCancelTerminatesLocalRzAndCleansStaging() async throws {
        let tools = try realTools()
        let fm = FileManager.default
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        let dest = root.appendingPathComponent("dest")
        try fm.createDirectory(at: src, withIntermediateDirectories: false)
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        let source = src.appendingPathComponent("cancel-me.bin")
        let data = Data((0..<5_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
        try data.write(to: source)

        let remote = try ZModemTransfer(.send(source), tools: tools)
        let view = MXTerminalView(paneID: UUID())
        let writer = DispatchQueue(label: "macxterm.tests.zma.cancel.writer")
        let readError = ZModemAutoLockedBox<Error?>(nil)
        view.onInput = { chunk in
            writer.async {
                do { try remote.writeFromPeer(chunk) } catch { readError.value = error }
            }
        }
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { dest }
        config.makeEngine = { try ZModemTransfer($0, tools: tools) }
        config.progressInterval = 0.02
        view.zModemConfiguration = config
        let remoteDone = DispatchGroup()
        remoteDone.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { remoteDone.leave() }
            do {
                while let chunk = try remote.readForPeer() {
                    DispatchQueue.main.async { view.feed(chunk) }
                }
            } catch { readError.value = error }
        }
        await expectZModem(timeout: 10) { view.isZModemTransferActive && view.zModemBytesReceived > 100_000 }
        view.cancelZModemTransfer()
        XCTAssertEqual(view.zModemStatusText, "ZModem 传输已取消")
        XCTAssertTrue(view.isZModemTailFiltering)
        let exited = await waitForZModem(timeout: 10) { remoteDone.wait(timeout: .now()) == .success }
        XCTAssertTrue(exited, "远端 sz 应在收到足够 CAN 后退出")
        writer.sync {}
        if !exited { remote.cancel(); _ = try? remote.finish() }
        // 本地 rz 被终止后暂存目录应清理，且不会发布半成品。
        await expectZModem(timeout: 5) { ((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).filter { $0.hasPrefix(".zmodem-") }.isEmpty }
        let leftovers = ((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).filter { $0.hasPrefix(".zmodem-") }
        XCTAssertTrue(leftovers.isEmpty)
        XCTAssertTrue(((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).isEmpty)
        // 取消后普通终端输出恢复（取消瞬间仍在途的协议数据可能先到达；尾包窗口本身由假引擎视图测试确定性覆盖）。
        view.feed(Data("shell-ready$ ".utf8))
        XCTAssertTrue(view.screen.plainText.contains("shell-ready$"))
    }
}

// MARK: - Injectables: transport watchdog and shared send source

final class ZModemTransportWatchdogTests: XCTestCase {
    func testTracksLocalPIDExitPaneCloseAndIgnoresRemotePanes() {
        var watchdog = ZModemTransportWatchdog()
        let local = UUID()
        XCTAssertNil(watchdog.observe(pane: local, snapshot: ZModemPaneSnapshot(isOpen: true, isLocalProcess: true, processIdentifier: 123)))
        XCTAssertEqual(watchdog.knownPanes, [local])
        XCTAssertNil(watchdog.observe(pane: local, snapshot: ZModemPaneSnapshot(isOpen: true, isLocalProcess: true, processIdentifier: 123)))
        XCTAssertEqual(watchdog.observe(pane: local, snapshot: ZModemPaneSnapshot(isOpen: true, isLocalProcess: true, processIdentifier: nil)), .localProcessExited)
        XCTAssertNil(watchdog.observe(pane: local, snapshot: ZModemPaneSnapshot(isOpen: true, isLocalProcess: true, processIdentifier: 456)))
        XCTAssertEqual(watchdog.observe(pane: local, snapshot: nil), .paneClosed)
        XCTAssertEqual(watchdog.observe(pane: local, snapshot: ZModemPaneSnapshot(isOpen: false, isLocalProcess: false, processIdentifier: nil)), .paneClosed)
        let remote = UUID()
        XCTAssertNil(watchdog.observe(pane: remote, snapshot: ZModemPaneSnapshot(isOpen: true, isLocalProcess: false, processIdentifier: nil)))
        XCTAssertNil(watchdog.observe(pane: remote, snapshot: ZModemPaneSnapshot(isOpen: true, isLocalProcess: false, processIdentifier: 999)))
        XCTAssertFalse(watchdog.knownPanes.contains(remote))
        watchdog.forget(local)
        XCTAssertTrue(watchdog.knownPanes.isEmpty)
    }

    @MainActor
    func testWatchdogObservesRealLocalPTYExitAndTabRemoval() async throws {
        let manager = TabManager()
        guard let tab = manager.createTab(command: "/bin/sh") else {
            return XCTFail("failed to start local PTY")
        }
        let pane = tab.activePaneID
        let pid = try XCTUnwrap(manager.processIdentifier(for: pane))
        var watchdog = ZModemTransportWatchdog()
        XCTAssertNil(watchdog.observe(pane: pane, snapshot: ZModemPaneSnapshot(isOpen: true, isLocalProcess: true, processIdentifier: pid)))
        XCTAssertTrue(manager.write("exit\n", to: pane))
        await expectZModem { manager.tabs.isEmpty }
        XCTAssertEqual(watchdog.observe(pane: pane, snapshot: ZModemPaneSnapshot(isOpen: false, isLocalProcess: false, processIdentifier: nil)), .paneClosed)
        XCTAssertNil(manager.processIdentifier(for: pane))
    }
}

@MainActor
final class ZModemPanelSendSourceTests: XCTestCase {
    override func tearDown() {
        ZModemSendSourceStore.shared.clear()
        super.tearDown()
    }

    func testPanelChoiceAuthorizesOnlyTargetPaneAndReceiveModeDoesNotOverwrite() async throws {
        ZModemSendSourceStore.shared.clear()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zma-panel-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("selected-send.bin")
        try Data("panel-source".utf8).write(to: source)
        let transport = MXZModemTransport(writeToPeer: { _ in true }, setPeerDataHandler: { _ in })
        let panel = MXZModemPanelController(from: nil, transport: transport)
        defer { panel.panelWillClose() }
        let pane = UUID()
        panel.targetPaneID = pane
        panel.targetDestination = "user@10.0.0.1:22"
        var offered: [Bool] = []
        var candidateEvents: [(UUID, URL)] = []
        panel.onSendFileSelected = { candidateEvents.append(($0, $1)) }
        panel.localFilePicker = { allowFiles in offered.append(allowFiles); return source }
        panel.chooseLocal()
        XCTAssertEqual(offered, [true])
        XCTAssertEqual(candidateEvents.map(\.0), [pane], "选择发送文件应通知宿主记录该窗格候选")
        XCTAssertEqual(candidateEvents.map(\.1), [source])
        // 仅目标窗格获得授权，其他窗格/另一主机不拿得到该文件。
        XCTAssertNotNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22"))
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: UUID(), destination: "user@10.0.0.1:22"))
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.2:22"))
        // 旧的进程级 pendingSendFile 属性已移除；只保留按窗格的授权查询。

        // 接收模式选择目录不得覆盖该窗格发送授权。
        let receiveDir = root.appendingPathComponent("recv")
        try fm.createDirectory(at: receiveDir, withIntermediateDirectories: false)
        panel.selectDirection(send: false)
        panel.localFilePicker = { allowFiles in offered.append(allowFiles); return receiveDir }
        panel.chooseLocal()
        XCTAssertEqual(offered, [true, false])
        XCTAssertNotNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22"))

        // 另一窗格（模拟分屏）没有授权：B01 只产生确认请求，不启动引擎也不写入授权文件。
        let other = MXTerminalView(paneID: UUID())
        other.zModemPaneID = other.paneID
        other.zModemDestination = { "user@10.0.0.1:22" }
        other.zModemSendCandidate = { source }
        other.zModemSendAuthorization = { ZModemSendSourceStore.shared.validAuthorization(for: other.paneID, destination: "user@10.0.0.1:22") }
        var otherTouched: [URL] = []
        other.zModemConfirmationPresenter = { request in otherTouched.append(request.file) }
        let fakeOther = ZModemAutoFakeEngine()
        other.zModemConfiguration.makeEngine = { _ in fakeOther }
        other.onInput = { _ in }
        other.feed(zmaSendHeader + Data("upload".utf8))
        await expectZModem { other.pendingZModemSendRequest != nil && !other.isZModemTransferActive }
        XCTAssertEqual(otherTouched, [source])
        XCTAssertTrue(fakeOther.receivedData.isEmpty, "未确认窗格不得启动引擎/写入协议数据")
        XCTAssertEqual(other.pendingZModemSendRequest?.file, source)
        XCTAssertNotNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22"),
                        "其他窗格待确认不得消费目标窗格的授权")
        other.rejectPendingZModemSend()
        XCTAssertNil(other.pendingZModemSendRequest)
    }

    func testPanelCloseAndMissingPaneDoNotLeaveUsableAuthorization() async throws {
        ZModemSendSourceStore.shared.clear()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zma-panel-close-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("sensitive.bin")
        try Data("secret".utf8).write(to: source)
        let transport = MXZModemTransport(writeToPeer: { _ in true }, setPeerDataHandler: { _ in })
        let pane = UUID()
        let panel = MXZModemPanelController(from: nil, transport: transport)
        panel.targetPaneID = pane
        panel.targetDestination = "user@10.0.0.1:22"
        panel.localFilePicker = { _ in source }
        panel.chooseLocal()
        XCTAssertNotNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22"))
        panel.panelWillClose()
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22"), "关闭面板后未消费授权应撤销")
        XCTAssertNil(ZModemSendSourceStore.shared.request(for: pane))

        // 没有目标窗格时（如主页）选择只回填路径，不创建任何授权。
        let noPane = MXZModemPanelController(from: nil, transport: transport)
        noPane.localFilePicker = { _ in source }
        noPane.chooseLocal()
        noPane.panelWillClose()
        XCTAssertTrue(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "") == nil)
    }

    func testAuthorizedPaneSendsOnceConsumesAuthorizationAndExpires() async throws {
        ZModemSendSourceStore.shared.clear()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zma-auth-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("once.bin")
        try Data("once-payload".utf8).write(to: source)
        let pane = UUID()
        ZModemSendSourceStore.shared.authorize(paneID: pane, file: source, destination: "user@10.0.0.1:22", lifetime: 60)

        let view = MXTerminalView(paneID: pane)
        view.zModemPaneID = pane
        view.zModemDestination = { "user@10.0.0.1:22" }
        view.zModemSendCandidate = { source }
        view.zModemSendAuthorization = { ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22") }
        view.zModemCommitSendAuthorization = { ZModemSendSourceStore.shared.consumeAuthorization($0) }
        view.zModemRestoreSendAuthorization = { ZModemSendSourceStore.shared.restoreAuthorization($0) }
        let fake = ZModemAutoFakeEngine()
        fake.finishResult = .success([])
        let expected = zmaSendHeader + Data("upload".utf8)
        fake.onWrite = { engine, _ in if engine.receivedData == expected { engine.push(.data(Data("OK".utf8)), .end) } }
        let directions = ZModemAutoLockedBox<[ZModemTransfer.Direction]>([])
        view.zModemConfiguration.makeEngine = { direction in directions.value.append(direction); return fake }
        var remote = Data(); view.onInput = { remote.append($0) }
        view.feed(expected)
        await expectZModem { view.zModemStatusText?.hasPrefix("ZModem 发送完成") == true && !view.isZModemTransferActive }
        XCTAssertEqual(directions.value.count, 1)
        if case .send(let url) = directions.value[0] { XCTAssertEqual(url, source) } else { XCTFail("应由授权文件发送") }
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22"), "自动发送启动后授权应一次性消费")
        XCTAssertEqual(remote, Data("OK".utf8))
        XCTAssertTrue(view.zModemLastReceivedFiles.isEmpty)
        XCTAssertEqual(view.zModemSummary?.fileName, "once.bin")
        XCTAssertEqual(view.zModemSummary?.phase, .completed)
        // 消费后同一窗格再次收到 B01 必须重新确认，不能复用旧授权。
        view.feed(expected)
        await expectZModem { view.pendingZModemSendRequest != nil && !view.isZModemTransferActive }
        XCTAssertEqual(directions.value.count, 1)

        // 过期或主机不匹配的授权不能发送。
        ZModemSendSourceStore.shared.authorize(paneID: pane, file: source, destination: "user@10.0.0.1:22", lifetime: 0)
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22"))
        ZModemSendSourceStore.shared.authorize(paneID: pane, file: source, destination: "user@10.0.0.1:22", lifetime: 60)
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.9:22"))
        ZModemSendSourceStore.shared.revoke(paneID: pane)
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22"))
        XCTAssertNil(ZModemSendSourceStore.shared.request(for: pane))
    }

    func testConfirmationApprovalSendsExactlyOnceAndLaterRequestAsksAgain() async throws {
        ZModemSendSourceStore.shared.clear()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zma-confirm-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("approved.bin")
        try Data("approved-once".utf8).write(to: source)
        let pane = UUID()
        let view = MXTerminalView(paneID: pane)
        view.zModemPaneID = pane
        view.zModemDestination = { "user@10.0.0.1:22" }
        view.zModemSendCandidate = { source }
        view.zModemSendAuthorization = { ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22") }
        view.zModemCommitSendAuthorization = { ZModemSendSourceStore.shared.consumeAuthorization($0) }
        view.zModemRestoreSendAuthorization = { ZModemSendSourceStore.shared.restoreAuthorization($0) }
        let fake = ZModemAutoFakeEngine()
        fake.finishResult = .success([])
        let expected = zmaSendHeader + Data("upload".utf8)
        fake.onWrite = { engine, _ in if engine.receivedData == expected { engine.push(.data(Data("APPROVED-OK".utf8)), .end) } }
        let directions = ZModemAutoLockedBox<[ZModemTransfer.Direction]>([])
        view.zModemConfiguration.makeEngine = { direction in directions.value.append(direction); return fake }
        var remote = Data(); view.onInput = { remote.append($0) }
        var presented: [ZModemSendRequest] = []
        view.zModemConfirmationPresenter = { request in
            presented.append(request)
            XCTAssertTrue(ZModemSendSourceStore.shared.approve(request), "同意后只授权该窗格一次")
            view.approvePendingZModemSend()
            view.feed(Data([0x2A, 0x2A, 0x18, 0x42, 0x30, 0x31]) + Data("upload".utf8))
        }
        view.feed(expected)
        await expectZModem { view.zModemStatusText?.hasPrefix("ZModem 发送完成") == true && !view.isZModemTransferActive }
        XCTAssertEqual(presented.count, 1)
        XCTAssertEqual(presented.first?.file, source)
        XCTAssertEqual(presented.first?.fileSize, 13)
        XCTAssertEqual(presented.first?.destination, "user@10.0.0.1:22")
        XCTAssertEqual(directions.value.count, 1)
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "user@10.0.0.1:22"))
        XCTAssertEqual(remote, Data("APPROVED-OK".utf8))
        // 第二次请求再次要求确认（presenter 中拒绝，不启动引擎）。
        view.zModemConfirmationPresenter = { request in
            presented.append(request)
            view.rejectPendingZModemSend()
        }
        view.feed(expected)
        await expectZModem { presented.count == 2 && view.zModemStatusText?.contains("未授权发送") == true && !view.isZModemTransferActive }
        XCTAssertEqual(directions.value.count, 1, "拒绝后不得启动第二次发送")
        XCTAssertTrue(remote.suffix(ZModemAutoSession.abortSequence.count) == ZModemAutoSession.abortSequence, "拒绝应向远端回写取消序列")
        XCTAssertNil(view.pendingZModemSendRequest)
        // 授权文件被删除后即使批准也应拒绝。
        try fm.removeItem(at: source)
        let request = ZModemSendRequest(paneID: pane, file: source, fileSize: 13, destination: "user@10.0.0.1:22")
        XCTAssertFalse(ZModemSendSourceStore.shared.approve(request))
    }

    func testCancelAfterEngineStartedDoesNotRestoreConsumedAuthorization() async throws {
        ZModemSendSourceStore.shared.clear()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zma-commit-cancel-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("started.bin")
        try Data("started-once".utf8).write(to: source)
        let pane = UUID()
        ZModemSendSourceStore.shared.authorize(paneID: pane, file: source, destination: "本地终端", lifetime: 60)
        let view = MXTerminalView(paneID: pane)
        view.zModemPaneID = pane
        view.zModemDestination = { "本地终端" }
        view.zModemSendAuthorization = { ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "本地终端") }
        view.zModemCommitSendAuthorization = { ZModemSendSourceStore.shared.consumeAuthorization($0) }
        view.zModemRestoreSendAuthorization = { ZModemSendSourceStore.shared.restoreAuthorization($0) }
        let fake = ZModemAutoFakeEngine()
        // 让引擎持续等待对端输入，以确定性地在启动提交之后取消。
        fake.onWrite = { _, _ in }
        view.zModemConfiguration.makeEngine = { _ in fake }
        view.onInput = { _ in }
        view.feed(zmaSendHeader + Data("pending".utf8))
        await expectZModem { view.isZModemTransferActive && fake.readWaitCount > 0 }
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "本地终端"), "引擎启动时即应消费授权")
        view.cancelZModemTransfer()
        await expectZModem { !view.isZModemTransferActive }
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "本地终端"), "取消已启动的传输不得恢复一次性授权")
        XCTAssertEqual(fake.cancelCount, 1)
        XCTAssertGreaterThanOrEqual(fake.finishCount, 0)
    }

    func testEngineCreationFailureRestoresOneTimeAuthorization() async throws {
        ZModemSendSourceStore.shared.clear()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zma-preengine-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("retry.bin")
        try Data("retry".utf8).write(to: source)
        let pane = UUID()
        ZModemSendSourceStore.shared.authorize(paneID: pane, file: source, destination: "本地终端", lifetime: 60)
        let view = MXTerminalView(paneID: pane)
        view.zModemPaneID = pane
        view.zModemDestination = { "本地终端" }
        view.zModemSendAuthorization = { ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "本地终端") }
        view.zModemCommitSendAuthorization = { ZModemSendSourceStore.shared.consumeAuthorization($0) }
        view.zModemRestoreSendAuthorization = { ZModemSendSourceStore.shared.restoreAuthorization($0) }
        var failEngine = true
        let fake = ZModemAutoFakeEngine()
        fake.finishResult = .success([])
        view.zModemConfiguration.makeEngine = { _ in
            if failEngine { failEngine = false; throw ZModemError.missingDependency("test") }
            return fake
        }
        view.onInput = { _ in }
        view.feed(zmaSendHeader + Data("retry".utf8))
        await expectZModem { view.zModemStatusText?.contains("失败") == true && !view.isZModemTransferActive }
        XCTAssertNotNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "本地终端"),
                        "引擎尚未启动的失败应归还授权")
        // 归还后同一窗格可以再次触发并成功启动，授权随后消费。
        fake.onWrite = { engine, _ in if engine.receivedData == zmaSendHeader + Data("retry".utf8) { engine.push(.data(Data("OK".utf8)), .end) } }
        view.feed(zmaSendHeader + Data("retry".utf8))
        await expectZModem { view.zModemStatusText?.hasPrefix("ZModem 发送完成") == true && !view.isZModemTransferActive }
        XCTAssertNil(ZModemSendSourceStore.shared.validAuthorization(for: pane, destination: "本地终端"))
        XCTAssertEqual(fake.finishCount, 1)
    }

    func testLegacyStaticProviderSendReportsFileName() async throws {
        let view = MXTerminalView(paneID: UUID())
        let source = URL(fileURLWithPath: "/tmp/zma-legacy-static-upload.bin")
        let fake = ZModemAutoFakeEngine()
        fake.finishResult = .success([])
        let expected = zmaSendHeader + Data("upload".utf8)
        fake.onWrite = { engine, _ in if engine.receivedData == expected { engine.push(.data(Data("LEGACY-OK".utf8)), .end) } }
        var config = ZModemAutoConfiguration()
        config.pendingSendFile = { source }
        config.makeEngine = { _ in fake }
        view.zModemConfiguration = config
        var remote = Data(); view.onInput = { remote.append($0) }
        view.feed(expected)
        await expectZModem { view.zModemStatusText == "ZModem 发送完成：zma-legacy-static-upload.bin" && !view.isZModemTransferActive }
        XCTAssertEqual(remote, Data("LEGACY-OK".utf8))
        XCTAssertEqual(view.zModemBytesSent, 9)
        XCTAssertEqual(view.zModemBytesReceived, expected.count)
        XCTAssertEqual(view.zModemProgressText, "zma-legacy-static-upload.bin · 已发送 9 字节")
    }

    func testKnownOutputStreamNormalizesCrossChunkWaitingPromptWithoutAlteringOtherText() {
        let waiting = Data("rz (lrz) waiting to receive.".utf8)
        let nl = Data([0x0A])
        let cases: [(String, [Data], Data)] = [
            ("整块无换行", [waiting], waiting + nl),
            ("整块已有换行", [waiting + nl], waiting + nl),
            ("逐字节拼接后完整清洗", [waiting.reduce(Data()) { $0 + Data([$1]) }], waiting + nl),
            ("跨块+陈旧百分号", [waiting + Data("% ".utf8), Data("echo AFTER".utf8)], waiting + nl + Data(" echo AFTER".utf8)),
            ("普通文本", [Data("waiting to receive. echo hi\n".utf8)], Data("waiting to receive. echo hi\n".utf8)),
            ("仅前缀", [Data("rz (lrz) waiting".utf8)], Data("rz (lrz) waiting".utf8)),
        ]
        for (name, chunks, expected) in cases {
            var stream = ZModemKnownOutputPending()
            var out = Data()
            for chunk in chunks { out.append(stream.consume(chunk)) }
            out.append(stream.flush())
            XCTAssertEqual(out, expected, name)
        }
    }

    func testCleaningKnownOutputHandlesPromptInMiddleAndSplitPercent() {
        let waiting = "rz (lrz) waiting to receive."
        let out = ZModemKnownOutput.cleaning(Data("small32@host % \(waiting)% echo HI\n".utf8))
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "small32@host % \(waiting)\n echo HI\n", "got=\(String(decoding: out, as: UTF8.self).debugDescription)")
        let split = ZModemKnownOutput.cleaning(Data("pre \(waiting)%".utf8))
            + ZModemKnownOutput.cleaning(Data(" echo HI\n".utf8))
        XCTAssertEqual(String(decoding: split, as: UTF8.self), "pre \(waiting)\n echo HI\n", "got=\(String(decoding: split, as: UTF8.self).debugDescription)")
        var pending = ZModemKnownOutputPending()
        let waitData = Data(waiting.utf8)
        var streamOut = pending.consume(Data("pre ".utf8) + waitData)
        streamOut.append(pending.consume(Data("% ".utf8) + Data("echo HI\n".utf8)))
        streamOut.append(pending.flush())
        XCTAssertEqual(String(decoding: streamOut, as: UTF8.self), "pre \(waiting)\n echo HI\n", "got=\(String(decoding: streamOut, as: UTF8.self).debugDescription)")
    }

    func testCleaningKnownRzWaitNoiseKeepsOtherOutputIntact() {
        let noisy = Data("rz (lrz) waiting to receive.%".utf8)
        XCTAssertEqual(ZModemKnownOutput.cleaning(noisy), Data("rz (lrz) waiting to receive.\n".utf8), "got=\(String(decoding: ZModemKnownOutput.cleaning(noisy), as: UTF8.self).debugDescription)")
        let already = Data("rz (lrz) waiting to receive.\r\nuser@host$ ".utf8)
        XCTAssertEqual(ZModemKnownOutput.cleaning(already), already)
        let other = Data("server says hello%".utf8)
        XCTAssertEqual(ZModemKnownOutput.cleaning(other), other)
        XCTAssertEqual(ZModemKnownOutput.cleaning(Data("rz (lrz) waiting to receive.".utf8)), Data("rz (lrz) waiting to receive.\n".utf8))
    }
}
