import AppKit
import Foundation

/// 封装 SSHConnection / SSHSession 的生命周期，并借助 ConnectionManager 做指数退避自动重连。
///
/// ```swift
/// let controller = MXSSHReconnectController(
///     config: SSHConfig(host: "10.0.0.1", user: "user"),
///     onStateChange: { print($0) }
/// )
/// controller.start()
/// ```
public final class MXSSHReconnectController: @unchecked Sendable {
    public typealias HostKeyConfirmation = (String) -> Bool
    public typealias ConnectedHandler = () -> Void
    public typealias OutputHandler = (Data) -> Void
    public typealias ExitHandler = (Int32?) -> Void
    public typealias StateHandler = (ConnectionState) -> Void

    private let config: SSHConfig
    private let hostKeyConfirmation: HostKeyConfirmation
    private let onConnected: ConnectedHandler?
    private let onOutput: OutputHandler?
    private let onExit: ExitHandler?
    private let onStateChange: StateHandler?
    private let cols: UInt16
    private let rows: UInt16

    private let lock = NSLock()
    private var isStopped = true
    private var generation: UInt64 = 0
    private var disconnectHandled = false
    private var approvedFingerprints: Set<String> = []
    private var connection: SSHConnection?
    private var session: SSHSession?

    private var manager: ConnectionManager!

    public init(config: SSHConfig,
                policy: ConnectionRetryPolicy = ConnectionRetryPolicy(),
                maxAttempts: Int = 5,
                cols: UInt16 = 120,
                rows: UInt16 = 32,
                hostKeyConfirmation: HostKeyConfirmation? = nil,
                onConnected: ConnectedHandler? = nil,
                onOutput: OutputHandler? = nil,
                onExit: ExitHandler? = nil,
                onStateChange: StateHandler? = nil) {
        self.config = config
        self.cols = cols
        self.rows = rows
        self.hostKeyConfirmation = hostKeyConfirmation ?? Self.defaultHostKeyConfirmation(host: config.host)
        self.onConnected = onConnected
        self.onOutput = onOutput
        self.onExit = onExit
        self.onStateChange = onStateChange
        let manager = ConnectionManager(policy: policy, maxAttempts: maxAttempts) { [weak self] in
            guard let self else { throw SSHError.notConnected }
            try await self.performAttempt()
        }
        self.manager = manager
        manager.onStateChange { [weak self] state in
            DispatchQueue.main.async { [weak self] in
                self?.onStateChange?(state)
            }
        }
    }

    deinit {
        stop()
        lock.lock()
        let oldSession = session
        let oldConnection = connection
        session = nil
        connection = nil
        lock.unlock()
        guard oldSession != nil || oldConnection != nil else { return }
        // SSHConnection.close() 会阻塞等待 NIO closeFuture；deinit 可能发生在主线程，不能同步关闭。
        Task.detached {
            oldSession?.close()
            oldConnection?.close()
        }
    }

    public var state: ConnectionState { manager.state }
    public var lastErrorDescription: String? { manager.lastErrorDescription }

    /// 默认主机密钥确认：主线程弹窗展示 SHA256 指纹，首个按钮「取消」即默认选择。
    public static func defaultHostKeyConfirmation(host: String) -> HostKeyConfirmation {
        { fingerprint in
            let prompt = {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "确认主机密钥：\(host)"
                alert.informativeText = "无法确认 \(host) 的主机密钥指纹：\(fingerprint)。\n仅在确认指纹可信后继续。"
                alert.addButton(withTitle: "取消")
                alert.addButton(withTitle: "继续连接")
                return alert.runModal() == .alertSecondButtonReturn
            }
            return Thread.isMainThread ? prompt() : DispatchQueue.main.sync(execute: prompt)
        }
    }

    public func start() {
        lock.lock()
        let wasStopped = isStopped
        if wasStopped {
            isStopped = false
            generation &+= 1
            disconnectHandled = false
        }
        lock.unlock()
        manager.start()
    }

    public func stop() {
        lock.lock()
        guard !isStopped else { lock.unlock(); return }
        isStopped = true
        generation &+= 1
        let stoppedGeneration = generation
        disconnectHandled = true
        lock.unlock()
        manager.stop()
        // SSHConnection.close() 会在 NIO closeFuture 上阻塞等待，不能占用调用方线程。
        Task.detached { [weak self] in
            guard let self, self.isStoppedGeneration(stoppedGeneration) else { return }
            self.closeCurrent()
        }
    }

    public func retryNow() {
        guard !isStopped else { return }
        manager.retryNow()
    }

    public func write(_ data: Data) {
        lock.lock()
        let shell = isStopped ? nil : session
        lock.unlock()
        shell?.write(data: data)
    }

    public func resize(cols: UInt16, rows: UInt16) {
        lock.lock()
        let shell = isStopped ? nil : session
        lock.unlock()
        shell?.resize(cols: cols, rows: rows)
    }

    private func performAttempt() async throws {
        let gen = try prepareAttempt()
        // SSHConnection.connect / SSHSession.start 为阻塞调用，放到 detached 任务执行。
        try await Task.detached { [weak self] in
            guard let self else { throw SSHError.notConnected }
            try self.openConnection(gen: gen)
        }.value
    }

    private func prepareAttempt() throws -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopped else { throw SSHError.notConnected }
        generation &+= 1
        disconnectHandled = false
        return generation
    }

    private func openConnection(gen: UInt64) throws {
        closeCurrent()

        let conn = try SSHConnection(config: config)
        do {
            try conn.connect(hostKeyPolicy: hostKeyPolicy(gen: gen))
        } catch {
            conn.close()
            throw error
        }
        guard isCurrent(gen) else {
            conn.close()
            throw SSHError.notConnected
        }

        let shell = SSHSession(connection: conn)
        shell.onOutput = { [weak self] data in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(gen) else { return }
                self.onOutput?(data)
            }
        }
        shell.onExit = { [weak self] status in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(gen) else { return }
                self.onExit?(status)
                self.handleDisconnect("SSH 会话已退出", gen: gen)
            }
        }
        // 先登记当前连接，避免 shell.start 期间提前触发的 onExit 清理不到新对象。
        lock.lock()
        self.connection = conn
        self.session = shell
        lock.unlock()
        do {
            try shell.start(cols: cols, rows: rows)
        } catch {
            closeCurrent()
            throw error
        }
        guard isCurrent(gen) else {
            closeCurrent()
            throw SSHError.notConnected
        }

        startConnectionMonitor(gen: gen)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            self.onConnected?()
        }
    }

    private func hostKeyPolicy(gen: UInt64) -> HostKeyPolicy {
        .custom { [weak self] key in
            guard let self else { return false }
            return self.confirmHostKey(HostKeyFingerprint.sha256(of: key), gen: gen)
        }
    }

    private func confirmHostKey(_ fingerprint: String, gen: UInt64) -> Bool {
        guard isCurrent(gen) else { return false }
        let key = "\(config.host):\(config.port):\(fingerprint)"
        lock.lock()
        let cached = approvedFingerprints.contains(key)
        lock.unlock()
        if cached { return true }
        // NIO 的主机密钥校验是同步回调，必须同步切到主线程才能弹 NSAlert。
        let approved: Bool
        if Thread.isMainThread {
            approved = hostKeyConfirmation(fingerprint)
        } else {
            var result = false
            DispatchQueue.main.sync { result = hostKeyConfirmation(fingerprint) }
            approved = result
        }
        guard isCurrent(gen) else { return false }
        if approved {
            lock.lock(); approvedFingerprints.insert(key); lock.unlock()
        }
        return approved
    }

    private func startConnectionMonitor(gen: UInt64) {
        Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.isCurrent(gen), let conn = self.currentConnection() else { return }
                if !conn.isActive {
                    self.handleDisconnect("SSH 连接已关闭", gen: gen)
                    return
                }
            }
        }
    }

    private func handleDisconnect(_ reason: String, gen: UInt64) {
        guard claimDisconnect(gen) else { return }
        Task.detached { [weak self] in
            guard let self, self.isLive(gen) else { return }
            self.closeCurrent()
            self.manager.connectionLost(reason)
        }
    }

    private func closeCurrent() {
        lock.lock()
        let oldSession = session
        let oldConnection = connection
        session = nil
        connection = nil
        lock.unlock()
        oldSession?.close()
        oldConnection?.close()
    }

    private func currentConnection() -> SSHConnection? {
        lock.lock()
        defer { lock.unlock() }
        return connection
    }

    private func claimDisconnect(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopped, generation == gen, !disconnectHandled else { return false }
        disconnectHandled = true
        return true
    }

    private func isStoppedGeneration(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped && generation == gen
    }

    private func isLive(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isStopped && generation == gen
    }

    private func isCurrent(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isStopped && generation == gen && !disconnectHandled
    }
}
