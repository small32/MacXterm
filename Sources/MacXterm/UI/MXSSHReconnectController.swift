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
    /// 发送授权/确认弹窗展示用的目标（user@host:port），不代表跨主机授权。
    var destinationDisplay: String {
        var value = ""
        if !config.user.isEmpty { value += config.user + "@" }
        value += config.host
        if config.port != 0 { value += ":\(config.port)" }
        return value
    }
    private let hostKeyConfirmation: HostKeyConfirmation
    private let onConnected: ConnectedHandler?
    private let onOutput: OutputHandler?
    private let onExit: ExitHandler?
    private let onStateChange: StateHandler?
    private var size: (cols: UInt16, rows: UInt16)
    private var shellStarted = false
    private var hint: String?

    var backendHint: String? { lock.withLock { hint } }
    var terminalSize: (cols: UInt16, rows: UInt16) { lock.withLock { size } }

    private let lock = NSLock()
    private var isStopped = true
    private var generation: UInt64 = 0
    private var disconnectHandled = false
    private var approvedFingerprints: Set<String> = []
    private var connection: SSHConnection?
    private var session: SSHSession?
    private var systemSession: SystemSSHSession?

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
        self.size = (cols, rows)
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
        let oldSystemSession = systemSession
        session = nil
        connection = nil
        systemSession = nil
        lock.unlock()
        guard oldSession != nil || oldConnection != nil || oldSystemSession != nil else { return }
        // SSHConnection.close() 会阻塞等待 NIO closeFuture；deinit 可能发生在主线程，不能同步关闭。
        Task.detached {
            oldSession?.close()
            oldConnection?.close()
            oldSystemSession?.close()
        }
    }

    public var state: ConnectionState { manager.state }
    public var lastErrorDescription: String? { manager.lastErrorDescription }
    /// ssh-agent 等待态回调（主线程）；用于展示可见等待和取消按钮。
    public var onAgentSigningState: ((SSHAgentSignState) -> Void)? {
        didSet { lock.lock(); let conn = connection; lock.unlock(); conn?.onAgentSigningState = onAgentSigningState }
    }

    /// 取消当前连接的 ssh-agent 签名尝试，不终止独立 ssh-agent。
    public func cancelAgentSigning() {
        lock.lock(); let conn = connection; lock.unlock()
        conn?.cancelAgentSigning()
    }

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

    @discardableResult
    public func write(_ data: Data) -> Bool {
        guard manager.isConnected else { return false }
        lock.lock()
        let shell = isStopped || disconnectHandled ? nil : session
        let systemShell = isStopped || disconnectHandled ? nil : systemSession
        lock.unlock()
        if let shell, shell.isRunning {
            shell.write(data: data)
        } else if let systemShell, systemShell.isRunning {
            systemShell.write(data: data)
        } else {
            return false
        }
        return true
    }

    public func resize(cols: UInt16, rows: UInt16) {
        guard cols > 0, rows > 0 else { return }
        lock.withLock {
            size = (cols, rows)
            if shellStarted && !isStopped { applySizeLocked() }
        }
    }

    private func applySizeLocked() {
        session?.resize(cols: size.cols, rows: size.rows)
        systemSession?.resize(cols: size.cols, rows: size.rows)
    }

    private func syncSizeAfterStart(gen: UInt64, initial: (UInt16, UInt16)) {
        lock.withLock {
            guard !isStopped, generation == gen else { return }
            shellStarted = true
            if size != initial { applySizeLocked() }
        }
    }

    private func performAttempt() async throws {
        let gen = try prepareAttempt()
        let plan = SystemSSHSupport.systemSSHAuthentication(for: config.authMethod)
        let backendHint = plan == nil ? SSHConfigOptInStatus.detectForPureSwift().statusBarHint
            : "加密私钥使用系统 ssh 认证（临时 known_hosts 严格校验）"
        try lock.withLock {
            guard generation == gen, !isStopped else { throw SSHError.notConnected }
            hint = backendHint
        }
        if backendHint != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(gen), case .connecting = self.state else { return }
                self.onStateChange?(self.state)
            }
        }
        if let plan {
            try await openSystemConnection(gen: gen, plan: plan)
            return
        }
        // 纯 Swift NIOSSH 不读取 ssh_config；记录状态供状态栏明确告知用户 opt-in 未生效。
        SSHConfigOptInState.shared.recordPureSwiftSession()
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
        hint = nil
        return generation
    }

    private func openConnection(gen: UInt64) throws {
        closeCurrent()

        let conn = try SSHConnection(config: config)
        conn.onAgentSigningState = onAgentSigningState
        // 在 connect 前登记，确保 agent 等待期间用户点击“取消等待”能找到当前连接的签名器。
        lock.lock()
        self.connection = conn
        lock.unlock()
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
        // 登记 shell，避免 shell.start 期间提前触发的 onExit 清理不到新对象。
        lock.lock()
        self.session = shell
        lock.unlock()
        do {
            let initial = terminalSize
            try shell.start(cols: initial.cols, rows: initial.rows)
            syncSizeAfterStart(gen: gen, initial: initial)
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

    /// 系统 ssh 路径：keyscan 取公钥 → 复用 hostKeyConfirmation 与已批准指纹缓存确认 → PTY 启动 ssh。
    private func openSystemConnection(gen: UInt64, plan: SystemSSHAuthPlan) async throws {
        guard isCurrent(gen) else { throw SSHError.notConnected }
        closeCurrent()

        let material: SystemSSHSupport.SystemSSHHostKeyMaterial
        if try SystemSSHSupport.resolvedTargetIfOptedIn(config: config) != nil {
            // 分组确认：跳板机与最终目标分别列出地址与 SHA-256 指纹，避免多跳时混成一段。
            material = try await SystemSSHSupport.prepareGroupedHostKeys(config: config) { [self] confirmation in
                let cacheKey = "optin:\(confirmation.flatText)"
                lock.lock()
                let cached = approvedFingerprints.contains(cacheKey)
                lock.unlock()
                if cached { return true }
                guard confirmSystemHostKeyDisplay(confirmation.displayText, gen: gen) else { return false }
                lock.lock(); approvedFingerprints.insert(cacheKey); lock.unlock()
                return true
            }
        } else {
            let hostKeys = try await SystemSSHSupport.fetchHostKeys(config: config)
            guard isCurrent(gen) else { throw SSHError.notConnected }
            guard confirmSystemHostKeys(hostKeys, gen: gen) else { throw SSHError.hostKeyRejected }
            material = SystemSSHSupport.SystemSSHHostKeyMaterial(
                entries: [(config.host, config.port, hostKeys)],
                knownHostsURL: try SystemSSHSupport.makeTemporaryKnownHosts(hostKeys: hostKeys, host: config.host, port: config.port),
                tempConfigURL: nil, resolved: nil)
        }
        guard isCurrent(gen) else {
            SystemSSHSupport.cleanupHostKeyMaterial(material)
            throw SSHError.notConnected
        }

        let shell = try SystemSSHSession(config: config, hostKeys: material.flatKeys, material: material, plan: plan)
        shell.onOutput = { [weak self] data in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(gen) else { return }
                self.onOutput?(data)
            }
        }
        shell.onExit = { [weak self, weak shell] status in
            DispatchQueue.main.async { [weak self, weak shell] in
                guard let self, self.isCurrent(gen) else { return }
                self.onExit?(status)
                // 未认证即退出属于连接阶段失败：performAttempt 抛出映射后的 SSHError，由 ConnectionManager 计入尝试次数并重试。
                // 已认证后的退出（含退出码 0）沿用现有语义：通知 onExit 后经 connectionLost 进入自动重连。
                guard shell?.isAuthenticated == true else { return }
                let reason = shell?.exitError?.localizedDescription ?? "SSH 会话已退出"
                self.handleSystemDisconnect(reason, gen: gen)
            }
        }
        setSystemSession(shell)
        do {
            let initial = terminalSize
            try shell.start(cols: initial.cols, rows: initial.rows)
            syncSizeAfterStart(gen: gen, initial: initial)
        } catch {
            closeCurrent()
            throw error
        }
        // 系统 ssh 在 spawn 后异步认证：等待 ssh -v 的 "Authenticated to ..." 标记或进程提前退出。
        let deadline = Date().addingTimeInterval(max(5.0, min(config.timeout, 120.0) * 2.0 + 2.0))
        while isCurrent(gen), shell.isRunning, !shell.isAuthenticated {
            if Date() >= deadline {
                _ = claimDisconnect(gen)
                closeCurrent()
                throw SSHError.connectFailed("SSH 连接或认证超时")
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard isLive(gen) else {
            closeCurrent()
            throw SSHError.notConnected
        }
        guard shell.isAuthenticated else {
            let error = shell.exitError ?? SSHError.connectFailed("SSH 连接在认证完成前关闭")
            closeCurrent()
            throw error
        }
        // 认证成功但进程可能立刻退出并已 claimDisconnect：仍返回成功让 ConnectionManager 记为 connected，
        // 再由 handleSystemDisconnect 的等待循环转入 connectionLost。
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            self.onConnected?()
        }
    }

    private func setSystemSession(_ shell: SystemSSHSession?) {
        lock.lock()
        systemSession = shell
        lock.unlock()
    }

    /// 对 keyscan 返回的整组主机密钥只弹一次确认；全部指纹已缓存时不再弹窗。批准后逐个写入现有指纹缓存。
    private func confirmSystemHostKeyDisplay(_ display: String, gen: UInt64) -> Bool {
        guard isCurrent(gen), !display.isEmpty else { return false }
        let approved: Bool
        if Thread.isMainThread {
            approved = hostKeyConfirmation(display)
        } else {
            var result = false
            DispatchQueue.main.sync { result = hostKeyConfirmation(display) }
            approved = result
        }
        return isCurrent(gen) && approved
    }

    private func confirmSystemHostKeys(_ hostKeys: [HostKeyLine], gen: UInt64) -> Bool {
        guard isCurrent(gen), !hostKeys.isEmpty else { return false }
        let cacheKeys = hostKeys.map { "\(config.host):\(config.port):\($0.fingerprint)" }
        lock.lock()
        let allCached = cacheKeys.allSatisfy { approvedFingerprints.contains($0) }
        lock.unlock()
        if allCached { return true }
        let display = hostKeys.map { "\($0.keyType) \($0.fingerprint)" }.joined(separator: "\n")
        let approved: Bool
        if Thread.isMainThread {
            approved = hostKeyConfirmation(display)
        } else {
            var result = false
            DispatchQueue.main.sync { result = hostKeyConfirmation(display) }
            approved = result
        }
        guard isCurrent(gen) else { return false }
        if approved {
            lock.lock()
            for key in cacheKeys { approvedFingerprints.insert(key) }
            lock.unlock()
        }
        return approved
    }

    /// 系统 ssh 退出后的重连：先等待本次 performAttempt 被 ConnectionManager 记为 connected，再通知 connectionLost。
    private func handleSystemDisconnect(_ reason: String, gen: UInt64) {
        guard claimDisconnect(gen) else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            for _ in 0..<200 {
                guard self.isLive(gen) else { return }
                if self.manager.state == .connected { break }
                if case .connecting = self.manager.state {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                    continue
                }
                break
            }
            guard self.isLive(gen) else { return }
            self.closeCurrent()
            self.manager.connectionLost(reason)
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
        shellStarted = false
        let oldSession = session
        let oldConnection = connection
        let oldSystemSession = systemSession
        session = nil
        connection = nil
        systemSession = nil
        lock.unlock()
        oldSession?.close()
        oldConnection?.close()
        oldSystemSession?.close()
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
