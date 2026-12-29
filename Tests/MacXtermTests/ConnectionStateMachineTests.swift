import XCTest
@testable import MacXterm

final class ConnectionStateMachineTests: XCTestCase {
    // MARK: - 退避策略

    func testExponentialBackoffDelays() {
        let policy = ConnectionRetryPolicy(baseDelay: 1, maxDelay: 30, multiplier: 2, jitterFraction: 0)
        let delays = (1...7).map { policy.delay(forRetry: $0) }
        XCTAssertEqual(delays, [1, 2, 4, 8, 16, 30, 30])
    }

    func testCustomBackoffPolicy() {
        let policy = ConnectionRetryPolicy(baseDelay: 0.5, maxDelay: 10, multiplier: 3)
        XCTAssertEqual((1...4).map { policy.delay(forRetry: $0) }, [0.5, 1.5, 4.5, 10])
        // retry < 1 视为 1
        XCTAssertEqual(policy.delay(forRetry: 0), 0.5)
    }

    func testBackoffWithJitterStaysWithinBounds() {
        let policy = ConnectionRetryPolicy(baseDelay: 2, maxDelay: 16, multiplier: 2, jitterFraction: 0.5)
        for retry in 1...6 {
            let raw = [2.0, 4.0, 8.0, 16.0, 16.0, 16.0][retry - 1]
            for _ in 0..<20 {
                let d = policy.delay(forRetry: retry)
                XCTAssertGreaterThanOrEqual(d, raw * 0.5 - 1e-9)
                XCTAssertLessThanOrEqual(d, raw + 1e-9)
            }
        }
    }

    // MARK: - 状态迁移

    func testInitialAndConnect() {
        var m = ConnectionStateMachine()
        XCTAssertEqual(m.state, .disconnected)
        XCTAssertFalse(m.isConnected)
        m.connect()
        XCTAssertEqual(m.state, .connecting(attempt: 1))
        m.connect() // 重复 connect 被忽略
        XCTAssertEqual(m.state, .connecting(attempt: 1))
        m.didConnect()
        XCTAssertEqual(m.state, .connected)
        XCTAssertTrue(m.isConnected)
    }

    func testFailuresFollowBackoffUntilMaxAttempts() {
        var m = ConnectionStateMachine(policy: ConnectionRetryPolicy(baseDelay: 1, maxDelay: 30), maxAttempts: 4)
        m.connect()
        // 第 1 次失败 → 等待 1s 重试
        m.didFail("timeout")
        XCTAssertEqual(m.state, .reconnecting(failedAttempts: 1, delay: 1))
        XCTAssertEqual(m.lastErrorDescription, "timeout")
        m.retryTimerFired()
        XCTAssertEqual(m.state, .connecting(attempt: 2))
        // 第 2 次失败 → 等待 2s
        m.didFail("refused")
        XCTAssertEqual(m.state, .reconnecting(failedAttempts: 2, delay: 2))
        m.retryTimerFired()
        XCTAssertEqual(m.state, .connecting(attempt: 3))
        m.didFail("reset")
        XCTAssertEqual(m.state, .reconnecting(failedAttempts: 3, delay: 4))
        m.retryTimerFired()
        XCTAssertEqual(m.state, .connecting(attempt: 4))
        // 第 4 次失败达到上限 → failed，不再重试
        m.didFail("still down")
        XCTAssertEqual(m.state, .failed(failedAttempts: 4))
        m.retryTimerFired()
        XCTAssertEqual(m.state, .failed(failedAttempts: 4), "failed 后计时器事件无效")
    }

    func testSuccessfulRetryResetsBackoff() {
        var m = ConnectionStateMachine(policy: ConnectionRetryPolicy(baseDelay: 1), maxAttempts: 5)
        m.connect()
        m.didFail("e1")
        XCTAssertEqual(m.state, .reconnecting(failedAttempts: 1, delay: 1))
        m.retryTimerFired()
        m.didFail("e2")
        XCTAssertEqual(m.state, .reconnecting(failedAttempts: 2, delay: 2))
        m.retryTimerFired()
        m.didConnect()
        XCTAssertEqual(m.state, .connected)
        XCTAssertNil(m.lastErrorDescription)
        // 连接丢线后重新从第 1 次退避开始（failedAttempts 计为 1，下次尝试从 2 号继续）
        m.connectionLost("broken pipe")
        XCTAssertEqual(m.state, .reconnecting(failedAttempts: 1, delay: 1))
        XCTAssertEqual(m.lastErrorDescription, "broken pipe")
        m.retryTimerFired()
        XCTAssertEqual(m.state, .connecting(attempt: 2))
        m.didFail("x")
        XCTAssertEqual(m.state, .reconnecting(failedAttempts: 2, delay: 2))
    }

    func testReconnectNowSkipsWait() {
        var m = ConnectionStateMachine()
        m.connect()
        m.didFail("e")
        m.reconnectNow()
        XCTAssertEqual(m.state, .connecting(attempt: 2))
        // failed 后立即重试
        var f = ConnectionStateMachine(maxAttempts: 1)
        f.connect()
        f.didFail("boom")
        XCTAssertEqual(f.state, .failed(failedAttempts: 1))
        f.reconnectNow()
        XCTAssertEqual(f.state, .connecting(attempt: 2))
        // disconnected 时 reconnectNow 等同于 connect
        var d = ConnectionStateMachine()
        d.reconnectNow()
        XCTAssertEqual(d.state, .connecting(attempt: 1))
    }

    func testDisconnectFromAnyState() {
        var m = ConnectionStateMachine()
        m.connect()
        m.disconnect()
        XCTAssertEqual(m.state, .disconnected)
        m.connect(); m.didConnect(); m.disconnect()
        XCTAssertEqual(m.state, .disconnected)
        m.connect(); m.didFail("e"); m.disconnect()
        XCTAssertEqual(m.state, .disconnected)
        // 断开后事件被忽略
        m.didFail("late")
        XCTAssertEqual(m.state, .disconnected)
        m.retryTimerFired()
        XCTAssertEqual(m.state, .disconnected)
    }

    func testInvalidEventsIgnored() {
        var m = ConnectionStateMachine()
        m.didConnect()
        XCTAssertEqual(m.state, .disconnected)
        m.connectionLost("x")
        XCTAssertEqual(m.state, .disconnected)
        m.retryTimerFired()
        XCTAssertEqual(m.state, .disconnected)
        m.connect()
        m.connectionLost("x") // 尚未连上，忽略
        XCTAssertEqual(m.state, .connecting(attempt: 1))
        m.didConnect()
        m.didFail("late fail") // 已连接，忽略
        XCTAssertEqual(m.state, .connected)
    }
}

/// 测试辅助：线程安全记录器。
final class Recorder<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ v: T) { lock.lock(); items.append(v); lock.unlock() }
    func snapshot() -> [T] { lock.lock(); defer { lock.unlock() }; return items }
}

/// 测试辅助：可取消的异步信号量式等待。
func waitUntil(timeout: TimeInterval = 3, _ condition: @escaping () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return condition()
}

final class ConnectionManagerTests: XCTestCase {
    func testLossBeforeAttemptReturnsRetriesWithoutPublishingDeadConnection() async {
        let attempts = Recorder<Int>()
        let states = Recorder<ConnectionState>()
        let release = Recorder<Bool>()
        let manager = ConnectionManager(policy: ConnectionRetryPolicy(), maxAttempts: 2, connect: {
            attempts.append(1)
            _ = await waitUntil { !release.snapshot().isEmpty }
        }, sleep: { _ in })
        manager.onStateChange { states.append($0) }
        manager.start()
        defer { manager.stop() }
        let started = await waitUntil { attempts.snapshot().count == 1 }
        XCTAssertTrue(started)
        manager.connectionLost("early exit")
        release.append(true)
        let recovered = await waitUntil { states.snapshot().last == .connected }
        XCTAssertTrue(recovered)
        XCTAssertEqual(attempts.snapshot().count, 2)
        XCTAssertEqual(states.snapshot().filter { $0 == .connected }.count, 1)
    }

    func testRetriesWithExponentialBackoffThenConnects() async {
        let attempts = Recorder<Int>()
        let sleeps = Recorder<TimeInterval>()
        let states = Recorder<String>()
        let manager = ConnectionManager(
            policy: ConnectionRetryPolicy(baseDelay: 1, maxDelay: 30, multiplier: 2, jitterFraction: 0),
            maxAttempts: 5,
            connect: {
                let n = attempts.snapshot().count + 1
                attempts.append(n)
                if n < 3 { throw NSError(domain: "test", code: n) }
            },
            sleep: { interval in sleeps.append(interval) }
        )
        manager.onStateChange { st in states.append("\(st)") }
        manager.start()
        let connected = await waitUntil { manager.state == .connected && states.snapshot().count >= 6 && sleeps.snapshot().count >= 2 }
        XCTAssertTrue(connected)
        XCTAssertEqual(attempts.snapshot(), [1, 2, 3])
        XCTAssertEqual(sleeps.snapshot(), [1.0, 2.0])
        XCTAssertEqual(states.snapshot(), [
            "connecting(attempt: 1)",
            "reconnecting(failedAttempts: 1, delay: 1.0)",
            "connecting(attempt: 2)",
            "reconnecting(failedAttempts: 2, delay: 2.0)",
            "connecting(attempt: 3)",
            "connected",
        ])
    }

    func testFailsAfterMaxAttempts() async {
        let attempts = Recorder<Int>()
        let sleeps = Recorder<TimeInterval>()
        let manager = ConnectionManager(
            policy: ConnectionRetryPolicy(baseDelay: 1, maxDelay: 8, multiplier: 2),
            maxAttempts: 3,
            connect: {
                attempts.append(attempts.snapshot().count + 1)
                throw NSError(domain: "test", code: -1)
            },
            sleep: { sleeps.append($0) }
        )
        manager.start()
        let failed = await waitUntil { if case .failed = manager.state { return true }; return false }
        XCTAssertTrue(failed)
        XCTAssertEqual(attempts.snapshot(), [1, 2, 3])
        XCTAssertEqual(sleeps.snapshot(), [1.0, 2.0])
        XCTAssertEqual(manager.state, .failed(failedAttempts: 3))
        XCTAssertFalse(manager.isConnected)
    }

    func testStopCancelsPendingRetry() async {
        let sleeps = Recorder<TimeInterval>()
        let attempts = Recorder<Int>()
        let manager = ConnectionManager(
            policy: ConnectionRetryPolicy(baseDelay: 1),
            maxAttempts: 5,
            connect: {
                attempts.append(attempts.snapshot().count + 1)
                throw NSError(domain: "test", code: 1)
            },
            sleep: { interval in
                sleeps.append(interval)
                // 模拟长时间退避等待，可被取消
                try await Task.sleep(nanoseconds: 5_000_000_000)
            }
        )
        manager.start()
        let waiting = await waitUntil { if case .reconnecting = manager.state { return true }; return false }
        XCTAssertTrue(waiting)
        manager.stop()
        XCTAssertEqual(manager.state, .disconnected)
        // 等待被取消后不应再发起新尝试
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(attempts.snapshot(), [1])
        XCTAssertFalse(manager.isConnected)
        manager.start() // stop 后可重新开始
        let reconnectAttempt = await waitUntil { attempts.snapshot().count == 2 }
        XCTAssertTrue(reconnectAttempt)
        manager.stop()
    }

    func testConnectionLostTriggersReconnect() async {
        let attempts = Recorder<Int>()
        let sleeps = Recorder<TimeInterval>()
        let manager = ConnectionManager(
            policy: ConnectionRetryPolicy(baseDelay: 1, maxDelay: 30, multiplier: 2),
            maxAttempts: 5,
            connect: {
                let n = attempts.snapshot().count + 1
                attempts.append(n)
                if n == 2 { throw NSError(domain: "test", code: 2) }
            },
            sleep: { sleeps.append($0) }
        )
        manager.start()
        let firstConnected = await waitUntil { manager.state == .connected }
        XCTAssertTrue(firstConnected)
        XCTAssertEqual(attempts.snapshot(), [1])
        // 链路断开 → 进入重连：等待 1s → attempt(1) 失败 → 等待 2s → attempt(2) 成功
        manager.connectionLost("broken pipe")
        let again = await waitUntil { manager.state == .connected && attempts.snapshot().count == 3 }
        XCTAssertTrue(again)
        XCTAssertEqual(attempts.snapshot(), [1, 2, 3])
        XCTAssertEqual(sleeps.snapshot(), [1.0, 2.0])
    }

    func testRetryNowSkipsBackoff() async {
        let attempts = Recorder<Int>()
        let manager = ConnectionManager(
            policy: ConnectionRetryPolicy(baseDelay: 60),
            maxAttempts: 5,
            connect: {
                let n = attempts.snapshot().count + 1
                attempts.append(n)
                if n == 1 { throw NSError(domain: "test", code: 1) }
            },
            sleep: { _ in
                // 长退避：只有被取消才会返回
                try await Task.sleep(nanoseconds: 60_000_000_000)
            }
        )
        manager.start()
        let waiting = await waitUntil { if case .reconnecting = manager.state { return true }; return false }
        XCTAssertTrue(waiting)
        XCTAssertEqual(attempts.snapshot(), [1])
        manager.retryNow()
        let connected = await waitUntil { manager.state == .connected }
        XCTAssertTrue(connected)
        XCTAssertEqual(attempts.snapshot(), [1, 2])
    }
}
