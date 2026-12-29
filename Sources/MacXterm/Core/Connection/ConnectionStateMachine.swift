import Foundation

/// 指数退避重连策略。
/// 第 1 次重试等待 `baseDelay`，之后每次 ×`multiplier`，上限 `maxDelay`；
/// `jitterFraction` 在 [0, 1] 之间给每次等待加随机浮动（0 表示确定值，便于测试）。
public struct ConnectionRetryPolicy: Equatable, Sendable {
    public var baseDelay: TimeInterval
    public var maxDelay: TimeInterval
    public var multiplier: Double
    public var jitterFraction: Double

    public init(baseDelay: TimeInterval = 1.0,
                maxDelay: TimeInterval = 30.0,
                multiplier: Double = 2.0,
                jitterFraction: Double = 0.0) {
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.multiplier = multiplier
        self.jitterFraction = jitterFraction
    }

    /// 第 retry 次重试（从 1 开始）的等待时长。
    public func delay(forRetry retry: Int) -> TimeInterval {
        let r = max(1, retry)
        let raw = baseDelay * pow(multiplier, Double(r - 1))
        let capped = min(maxDelay, raw)
        guard jitterFraction > 0 else { return capped }
        let fraction = max(0, min(1, jitterFraction))
        // 在 [capped*(1-fraction), capped] 之间取随机值
        let factor = 1.0 - fraction + Double.random(in: 0...1) * fraction
        return min(maxDelay, capped * factor)
    }
}

/// 连接状态机。
/// - `.disconnected`：初始/用户主动断开
/// - `.connecting(attempt:)`：第 attempt 次连接尝试进行中（从 1 开始）
/// - `.connected`：已连接
/// - `.reconnecting(failedAttempts:, delay:)`：连续失败 failedAttempts 次，等待 delay 秒后重试
/// - `.failed(failedAttempts:)`：达到最大尝试次数，停止自动重试
public enum ConnectionState: Equatable, Sendable {
    case disconnected
    case connecting(attempt: Int)
    case connected
    case reconnecting(failedAttempts: Int, delay: TimeInterval)
    case failed(failedAttempts: Int)
}

/// 纯逻辑连接状态机，可单测、无副作用。
public struct ConnectionStateMachine: Equatable, Sendable {
    public private(set) var state: ConnectionState = .disconnected
    public private(set) var lastErrorDescription: String?
    public let policy: ConnectionRetryPolicy
    public let maxAttempts: Int

    public init(policy: ConnectionRetryPolicy = ConnectionRetryPolicy(), maxAttempts: Int = 5) {
        self.policy = policy
        self.maxAttempts = max(1, maxAttempts)
    }

    public var isConnected: Bool { state == .connected }

    /// 用户点击连接。
    public mutating func connect() {
        switch state {
        case .disconnected, .failed:
            lastErrorDescription = nil
            state = .connecting(attempt: 1)
        case .connecting, .connected, .reconnecting:
            break // 已在连接中/已连接/等待重试，忽略重复请求
        }
    }

    /// 本次连接尝试成功。
    public mutating func didConnect() {
        if case .connecting = state {
            lastErrorDescription = nil
            state = .connected
        }
    }

    /// 本次连接尝试失败（只在 .connecting 时有效）。
    public mutating func didFail(_ error: String) {
        guard case .connecting(let attempt) = state else { return }
        lastErrorDescription = error
        if attempt >= maxAttempts {
            state = .failed(failedAttempts: attempt)
        } else {
            state = .reconnecting(failedAttempts: attempt, delay: policy.delay(forRetry: attempt))
        }
    }

    /// 已建立的连接丢失，进入自动重连：先等第 1 次退避，随后从第 2 次尝试继续计数。
    public mutating func connectionLost(_ error: String) {
        guard state == .connected else { return }
        lastErrorDescription = error
        state = .reconnecting(failedAttempts: 1, delay: policy.delay(forRetry: 1))
    }

    /// 退避计时结束，开始下一次尝试（只在 .reconnecting 时有效）。
    public mutating func retryTimerFired() {
        guard case .reconnecting(let failed, _) = state else { return }
        state = .connecting(attempt: failed + 1)
    }

    /// 用户在等待期间/失败后要求立即重试。
    public mutating func reconnectNow() {
        switch state {
        case .reconnecting(let failed, _):
            state = .connecting(attempt: failed + 1)
        case .failed(let attempts):
            lastErrorDescription = nil
            state = .connecting(attempt: attempts + 1)
        case .disconnected:
            lastErrorDescription = nil
            state = .connecting(attempt: 1)
        case .connecting, .connected:
            break
        }
    }

    /// 用户主动断开：任何状态都回到 .disconnected。
    public mutating func disconnect() {
        lastErrorDescription = nil
        state = .disconnected
    }
}

/// 驱动连接尝试与指数退避重连的执行器。
/// `connect` 每次尝试时被调用；`sleep` 可注入以便测试。
/// 状态变化通过 `onStateChange` 回调（在变化发生的线程上同步调用）。
public final class ConnectionManager: @unchecked Sendable {
    public typealias ConnectAttempt = @Sendable () async throws -> Void
    public typealias SleepFunction = @Sendable (TimeInterval) async throws -> Void

    private let lock = NSLock()
    private let connect: ConnectAttempt
    private let sleep: SleepFunction
    private var machine: ConnectionStateMachine
    private var worker: Task<Void, Never>?
    private var stateObserver: ((ConnectionState) -> Void)?
    private var generation: UInt64 = 0
    private var lossDuringAttempt: String?

    public init(policy: ConnectionRetryPolicy = ConnectionRetryPolicy(),
                maxAttempts: Int = 5,
                connect: @escaping ConnectAttempt) {
        self.machine = ConnectionStateMachine(policy: policy, maxAttempts: maxAttempts)
        self.connect = connect
        self.sleep = { interval in
            guard interval > 0 else { return }
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }

    /// 测试用：注入自定义等待函数（可瞬间返回并记录等待时长）。
    init(policy: ConnectionRetryPolicy,
         maxAttempts: Int,
         connect: @escaping ConnectAttempt,
         sleep: @escaping SleepFunction) {
        self.machine = ConnectionStateMachine(policy: policy, maxAttempts: maxAttempts)
        self.connect = connect
        self.sleep = sleep
    }

    public var state: ConnectionState {
        lock.lock(); defer { lock.unlock() }
        return machine.state
    }

    public var lastErrorDescription: String? {
        lock.lock(); defer { lock.unlock() }
        return machine.lastErrorDescription
    }

    public var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return machine.isConnected
    }

    /// 状态变化回调。
    public func onStateChange(_ observer: ((ConnectionState) -> Void)?) {
        lock.lock(); stateObserver = observer; lock.unlock()
    }

    /// 在锁内应用状态机迁移；返回 (旧状态, 新状态, 观察者)。调用者解锁后调用 `notify`。
    private func applyLocked(_ body: (inout ConnectionStateMachine) -> Void) -> (ConnectionState, ConnectionState, ((ConnectionState) -> Void)?) {
        let before = machine.state
        body(&machine)
        return (before, machine.state, stateObserver)
    }

    private static func notify(_ result: (ConnectionState, ConnectionState, ((ConnectionState) -> Void)?)) {
        let (before, after, observer) = result
        if before != after { observer?(after) }
    }

    private func spawnLocked(initialWait: Bool) {
        generation &+= 1
        lossDuringAttempt = nil
        let gen = generation
        worker = Task.detached { [weak self] in
            await self?.runLoop(generation: gen, initialWait: initialWait)
        }
    }

    /// 开始连接：进入 connecting(1)，并在后台执行尝试与重试。
    public func start() {
        lock.lock()
        if worker != nil { lock.unlock(); return }
        let change = applyLocked { $0.connect() }
        if case .connecting = machine.state {
            spawnLocked(initialWait: false)
        }
        lock.unlock()
        Self.notify(change)
    }

    /// 用户主动断开：取消重试、清空状态。
    public func stop() {
        lock.lock()
        worker?.cancel()
        worker = nil
        generation &+= 1
        let change = applyLocked { $0.disconnect() }
        lock.unlock()
        Self.notify(change)
    }

    /// 已连接的链路断开：通知状态机进入重连，并（若当前无执行循环）启动。
    public func connectionLost(_ error: String) {
        lock.lock()
        if case .connecting = machine.state {
            // 传输端可能先于 connect() 返回报告退出，必须与成功落账共用同一把锁。
            lossDuringAttempt = error
            lock.unlock()
            return
        }
        guard machine.state == .connected else { lock.unlock(); return }
        let change = applyLocked { $0.connectionLost(error) }
        if worker == nil { spawnLocked(initialWait: true) }
        lock.unlock()
        Self.notify(change)
    }

    /// 立即重试（跳过当前退避等待）。
    public func retryNow() {
        lock.lock()
        let wasWaiting: Bool
        switch machine.state {
        case .reconnecting, .failed: wasWaiting = true
        default: wasWaiting = false
        }
        if !wasWaiting { lock.unlock(); return }
        worker?.cancel()
        worker = nil
        let change = applyLocked { $0.reconnectNow() }
        spawnLocked(initialWait: false)
        lock.unlock()
        Self.notify(change)
    }

    private func isCurrent(_ gen: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation == gen
    }

    /// 锁内：若仍在重连等待则返回等待时长。
    private func pendingRetryDelay(_ gen: UInt64) -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        guard generation == gen else { return nil }
        if case .reconnecting(_, let delay) = machine.state { return delay }
        return nil
    }

    private func isConnecting(_ gen: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard generation == gen else { return false }
        if case .connecting = machine.state { return true }
        return false
    }

    /// 锁内：计时器到点，reconnecting → connecting。
    private func fireRetryTimer(_ gen: UInt64) -> (ConnectionState, ConnectionState, ((ConnectionState) -> Void)?)? {
        lock.lock(); defer { lock.unlock() }
        guard generation == gen else { return nil }
        return applyLocked { $0.retryTimerFired() }
    }

    /// 锁内：连接成功。
    private func markConnected(_ gen: UInt64) -> (ConnectionState, ConnectionState, ((ConnectionState) -> Void)?)? {
        lock.lock(); defer { lock.unlock() }
        guard generation == gen else { return nil }
        if let loss = lossDuringAttempt {
            lossDuringAttempt = nil
            let change = applyLocked { $0.didFail(loss) }
            if case .failed = machine.state { worker = nil }
            return change
        }
        let r = applyLocked { $0.didConnect() }
        if case .connected = machine.state { worker = nil }
        return r
    }

    /// 锁内：本次连接失败，返回新状态。
    private func markFailed(_ gen: UInt64, _ error: Error) -> (ConnectionState, (ConnectionState, ConnectionState, ((ConnectionState) -> Void)?)?) {
        lock.lock(); defer { lock.unlock() }
        guard generation == gen else { return (.disconnected, nil) }
        lossDuringAttempt = nil
        let r = applyLocked { $0.didFail("\(error)") }
        let st = machine.state
        if case .failed = st { worker = nil }
        return (st, r)
    }

    private func runLoop(generation gen: UInt64, initialWait: Bool) async {
        while true {
            if !isCurrent(gen) { return }
            if let delay = pendingRetryDelay(gen) {
                do { try await sleep(delay) } catch { finishIfCurrent(gen); return }
                guard let change = fireRetryTimer(gen) else { return }
                Self.notify(change)
            }
            guard isConnecting(gen) else {
                finishIfCurrent(gen)
                return
            }
            do {
                try await connect()
                guard let change = markConnected(gen) else { return }
                Self.notify(change)
                if case .reconnecting = change.1 { continue }
                return
            } catch {
                let (state, changeOpt) = markFailed(gen, error)
                if let change = changeOpt { Self.notify(change) }
                switch state {
                case .reconnecting: continue
                default: return
                }
            }
        }
    }

    private func finishIfCurrent(_ gen: UInt64) {
        lock.lock()
        if generation == gen { worker = nil }
        lock.unlock()
    }
}
