import Darwin
import Foundation

enum ZModemAutoError: LocalizedError, Equatable {
    case noSendFile
    /// 有可发送的候选文件但没有有效的一次性授权，需要宿主向用户确认。
    case needsSendConfirmation(file: URL, size: Int?)
    case sendAuthorizationExpired

    var errorDescription: String? {
        switch self {
        case .noSendFile: return "没有待发送文件"
        case .needsSendConfirmation: return "等待确认发送"
        case .sendAuthorizationExpired: return "发送授权已过期，请重新选择文件或确认"
        }
    }
}

enum ZModemAutoOutcome: Equatable {
    case completed(files: [URL])
    case cancelled(reason: String?)
    case failed(reason: String)
    /// 尚未启动引擎：对端 B01 请求发送但该窗格无有效授权，需宿主弹窗确认。
    case needsSendConfirmation(file: URL, size: Int?)
}

/// 自动会话的累计字节数：sent 为本地引擎读出发往对端的字节，received 为从对端写入本地引擎的字节。
struct ZModemProgress: Equatable, Sendable {
    let bytesSentToPeer: Int
    let bytesReceivedFromPeer: Int
    /// 发送方向本地文件的大小（字节）；接收方向为 nil。
    let expectedBytes: Int?

    init(bytesSentToPeer: Int, bytesReceivedFromPeer: Int, expectedBytes: Int? = nil) {
        self.bytesSentToPeer = bytesSentToPeer
        self.bytesReceivedFromPeer = bytesReceivedFromPeer
        self.expectedBytes = expectedBytes
    }
}

/// 一次针对具体终端窗格的自动发送授权：只绑定一个本地文件、一个窗格与授权目标主机，并有有效期。
struct ZModemSendAuthorization: Equatable, Sendable {
    let paneID: UUID
    let file: URL
    /// 授权时的目标展示（ssh 的 user@host:port 或本地终端），仅用于向用户明确展示，不用于放宽到其他主机。
    let destination: String
    let expiresAt: Date

    var isExpired: Bool { Date() >= expiresAt }
}

/// 待用户确认的远端发送请求：对端已发 B01 但该窗格没有有效授权，暂不启动任何引擎或发送数据。
public struct ZModemSendRequest: Equatable, Sendable {
    public let paneID: UUID
    public let file: URL
    public let fileSize: Int?
    public let destination: String

    public init(paneID: UUID, file: URL, fileSize: Int?, destination: String) {
        self.paneID = paneID
        self.file = file
        self.fileSize = fileSize
        self.destination = destination
    }
}

/// 自动发送的即时结果。返回 `.needsConfirmation` 时调用方必须展示确认 UI，并在用户允许后再次启动该窗格。
enum ZModemSendGateResult: Equatable, Sendable {
    case allowed(URL)
    case needsConfirmation
}

/// 按窗格保存发送授权与待确认请求；授权到期或一次性消费后失效，其他窗格/主机的远端 B01 不会拿到该文件。
final class ZModemSendSourceStore: @unchecked Sendable {
    static let shared = ZModemSendSourceStore()
    static let defaultLifetime: TimeInterval = 300

    private let lock = NSLock()
    private var authorizations: [UUID: ZModemSendAuthorization] = [:]
    private var requests: [UUID: ZModemSendRequest] = [:]

    init() {}

    /// 面板显式选择文件或用户确认后授权到指定窗格；不作用于其他窗格或分屏。
    func authorize(paneID: UUID, file: URL, destination: String, lifetime: TimeInterval = ZModemSendSourceStore.defaultLifetime) {
        guard file.isFileURL else { return }
        let expiresAt = Date(timeIntervalSinceNow: max(0, lifetime))
        lock.withLock {
            requests.removeValue(forKey: paneID)
            authorizations[paneID] = ZModemSendAuthorization(paneID: paneID, file: file,
                                                             destination: destination, expiresAt: expiresAt)
        }
    }

    /// 只有显式授权仍有效时返回授权记录；一次性消费由 `consumeAuthorization(_:)` 在引擎成功启动后执行。
    func validAuthorization(for paneID: UUID, destination: String) -> ZModemSendAuthorization? {
        lock.withLock {
            guard let authorization = authorizations[paneID] else { return nil }
            guard !authorization.isExpired else {
                authorizations.removeValue(forKey: paneID)
                return nil
            }
            guard destination.isEmpty || authorization.destination == destination else { return nil }
            guard FileManager.default.fileExists(atPath: authorization.file.path) else {
                authorizations.removeValue(forKey: paneID)
                return nil
            }
            return authorization
        }
    }

    /// 只有仍持有同一窗格同一文件的授权时才消费；避免旧引擎的收尾误删用户重新授权的新文件。
    func consumeAuthorization(_ authorization: ZModemSendAuthorization) {
        lock.withLock {
            guard let current = authorizations[authorization.paneID],
                  current.file == authorization.file, current.destination == authorization.destination else { return }
            authorizations.removeValue(forKey: authorization.paneID)
        }
    }

    /// 仅在引擎尚未成功启动（没有数据写入/传输未开始）时归还消费前的授权；窗格已撤销或过期不恢复。
    func restoreAuthorization(_ authorization: ZModemSendAuthorization) {
        guard !authorization.isExpired else { return }
        lock.withLock { () -> Void in
            if authorizations[authorization.paneID] == nil {
                authorizations[authorization.paneID] = authorization
            }
        }
    }

    func authorization(for paneID: UUID, destination: String = "") -> ZModemSendAuthorization? {
        lock.withLock {
            guard let authorization = authorizations[paneID], !authorization.isExpired,
                  destination.isEmpty || authorization.destination == destination else { return nil }
            return authorization
        }
    }

    func request(for paneID: UUID) -> ZModemSendRequest? {
        lock.withLock { requests[paneID] }
    }

    func setRequest(_ request: ZModemSendRequest) {
        lock.withLock { requests[request.paneID] = request }
    }

    /// 由待确认请求在用户同意后转为该窗格的一次性授权（文件必须仍可读）；返回是否成功。
    @discardableResult
    func approve(_ request: ZModemSendRequest, lifetime: TimeInterval = ZModemSendSourceStore.defaultLifetime) -> Bool {
        guard FileManager.default.fileExists(atPath: request.file.path) else {
            lock.withLock { () -> Void in requests.removeValue(forKey: request.paneID) }
            return false
        }
        authorize(paneID: request.paneID, file: request.file, destination: request.destination, lifetime: lifetime)
        return true
    }

    func clearRequest(for paneID: UUID) {
        lock.withLock { () -> Void in requests.removeValue(forKey: paneID) }
    }

    /// SSH/PTY 退出、断线、关闭标签或分屏时撤销该窗格全部授权与未决请求。
    func revoke(paneID: UUID) {
        lock.withLock { () -> Void in
            authorizations.removeValue(forKey: paneID)
            requests.removeValue(forKey: paneID)
        }
    }

    /// 兼容旧调用：清空全部授权与待确认请求（仅用于测试收尾/显式全局撤销）。
    func clear() {
        lock.withLock { () -> Void in
            authorizations.removeAll()
            requests.removeAll()
        }
    }

}

/// 自动会话依赖的最小引擎接口，生产环境由 ZModemTransfer 实现，测试可注入阻塞式假引擎。
protocol ZModemEngine: AnyObject, Sendable {
    func writeFromPeer(_ data: Data) throws
    func readForPeer() throws -> Data?
    func cancel()
    func finish() throws -> [URL]
    /// 协议收尾（对端 ZFIN 已确认）后提前关闭引擎输入，促使引擎立即退出而不必等待对端确认重传的 ZFIN。
    func closeInputEarly()
}

extension ZModemEngine {
    func closeInputEarly() {}
}

// 读、写、取消由会话分置不同队列，引擎自身只接触各自的管道端或进程信号。
extension ZModemTransfer: ZModemEngine, @unchecked Sendable {}

struct ZModemAutoConfiguration {
    /// 接收时解析落盘目录，在后台队列调用；默认按需创建 ~/Downloads/MacXterm ZModem。
    var receiveDirectory: () throws -> URL
    /// 旧的静态注入钩子（测试与显式调用者使用）：返回非 nil 时直接发送该文件，不做授权/确认检查。
    /// 生产路径不使用它，改由 `sendAuthorization` 按窗格检查、一次性消费或要求用户确认。
    var pendingSendFile: () -> URL?
    /// 远端 rz 发出 B01 时调用（后台队列）：返回本窗格当前有效授权（仅检查，不消费）；nil 表示需要用户确认。
    var sendAuthorization: (() -> ZModemSendAuthorization?)?
    /// 引擎成功启动后消费本次使用的授权（一次性）；启动前失败/取消不走这里。
    var commitSendAuthorization: ((ZModemSendAuthorization) -> Void)?
    /// 引擎尚未成功启动时归还本次消费的授权。
    var restoreSendAuthorization: ((ZModemSendAuthorization) -> Void)?
    /// 当前终端窗格与目标展示；未提供 paneID 时视为旧的静态注入/无窗格路径（不发确认请求）。
    var paneID: UUID?
    var destination: () -> String = { "本地终端" }
    /// 当前窗格无有效授权时，用于询问用户的候选文件（来自该窗格最近一次选择/确认，过期后仍需用户重新确认）。
    var sendCandidate: (() -> URL?)?
    /// 在后台队列创建真实或假引擎。
    var makeEngine: (ZModemTransfer.Direction) throws -> any ZModemEngine
    /// 主线程进度回调的最小间隔，测试可设为 0。
    var progressInterval: TimeInterval = 0.1
    /// 引擎启动后连续无读写字节往来超过该秒数即判定传输停滞并失败；防止对端/引擎挂起时会话无限等待。
    var stallTimeout: TimeInterval = 15

    init(receiveDirectory: @escaping () throws -> URL = { try ZModemAutoSession.defaultReceiveDirectory() },
         pendingSendFile: @escaping () -> URL? = { nil },
         makeEngine: @escaping (ZModemTransfer.Direction) throws -> any ZModemEngine = { try ZModemTransfer($0) },
         progressInterval: TimeInterval = 0.1,
         stallTimeout: TimeInterval = 15) {
        self.receiveDirectory = receiveDirectory
        self.pendingSendFile = pendingSendFile
        self.makeEngine = makeEngine
        self.progressInterval = progressInterval
        self.stallTimeout = stallTimeout
    }
}

/// 自动接管的驱动会话：writerQueue 负责建引擎与阻塞写，readerQueue 负责阻塞读；
/// 两者都不占用主线程，取消通过终止引擎让阻塞的管道调用返回。
final class ZModemAutoSession: @unchecked Sendable {
    // lrzsz 对端需要连续 10 个 CAN 才判定中止（实测 5 个会被忽略，远端 sz 继续等待/发送）。
    static let abortSequence = Data(repeating: 0x18, count: 10)

    private let direction: ZModemDirection
    private let configuration: ZModemAutoConfiguration
    private let onOutput: (Data) -> Void
    private let onCompletion: (ZModemAutoOutcome) -> Void
    private let onProgress: ((ZModemProgress) -> Void)?
    private let progressInterval: TimeInterval
    private let writerQueue: DispatchQueue
    private let readerQueue: DispatchQueue
    private let condition = NSCondition()
    private var pending: [Data] = []
    private var started = false
    private var cancelled = false
    private var finalizing = false
    private var finished = false
    private var readerDone = false
    private var readError: Error?
    private var engine: (any ZModemEngine)?
    private var bytesSentToPeer = 0
    private var bytesReceivedFromPeer = 0
    private var expectedTransferBytes: Int?
    private var consumedSendAuthorization: ZModemSendAuthorization?
    private var sendAuthorizationCommitted = false
    private var sendAuthorizationResolved = false
    private var engineCancelSent = false
    private var progressScheduled = false
    private var lastProgressDelivery: TimeInterval = 0
    /// 停滞看门狗与提前收尾：引擎最后一次读写字节往来时刻、停滞判定、提前关闭请求。
    private var lastEngineActivityAt: TimeInterval = 0
    private var stallTimedOut = false
    private var earlyShutdownRequested = false
    private var stallWatchdog: DispatchSourceTimer?
    private let stallTimeout: TimeInterval

    init(direction: ZModemDirection,
         configuration: ZModemAutoConfiguration,
         onOutput: @escaping (Data) -> Void,
         onCompletion: @escaping (ZModemAutoOutcome) -> Void,
         onProgress: ((ZModemProgress) -> Void)? = nil) {
        self.direction = direction
        self.configuration = configuration
        self.onOutput = onOutput
        self.onCompletion = onCompletion
        self.onProgress = onProgress
        self.progressInterval = max(0, configuration.progressInterval)
        self.stallTimeout = max(1, configuration.stallTimeout)
        let suffix = UUID().uuidString
        writerQueue = DispatchQueue(label: "macxterm.zmodem.auto.writer.\(suffix)", qos: .userInitiated)
        readerQueue = DispatchQueue(label: "macxterm.zmodem.auto.reader.\(suffix)", qos: .userInitiated)
    }

    deinit {
        cancel()
    }

    /// 主线程只做入队，不触碰引擎或管道。
    func enqueueFromPeer(_ data: Data) {
        guard !data.isEmpty else { return }
        condition.lock()
        if !cancelled && !finished && !readerDone {
            pending.append(data)
            condition.broadcast()
        }
        condition.unlock()
    }

    func start() {
        condition.lock()
        guard !started else {
            condition.unlock()
            return
        }
        started = true
        condition.unlock()
        writerQueue.async { [self] in run() }
    }

    /// 非阻塞：终止引擎以打断阻塞读/写，由 writerQueue 负责最终 finish 与暂存清理。
    func cancel() {
        condition.lock()
        cancelled = true
        let activeEngine = finalizing ? nil : engine
        let target = takeEngineCancelLocked(activeEngine)
        condition.broadcast()
        condition.unlock()
        target?.cancel()
    }

    private func takeEngineCancelLocked(_ target: (any ZModemEngine)?) -> (any ZModemEngine)? {
        guard !engineCancelSent, let target else { return nil }
        engineCancelSent = true
        return target
    }

    /// 宿主确认协议收尾（对端 ZFIN 已收且本地引擎已回最终 ZFIN）后调用：提前关闭引擎输入，
    /// 让引擎立即退出，而不必等待已退出的对端确认重传的 ZFIN（真实场景中该等待可达数十秒）。
    func requestEarlyEngineShutdown() {
        condition.lock()
        guard !finished && !cancelled && !earlyShutdownRequested, let target = engine else {
            condition.unlock()
            return
        }
        earlyShutdownRequested = true
        condition.unlock()
        target.closeInputEarly()
    }

    /// 引擎读写字节往来成功时刷新停滞看门狗的活性时刻。
    private func noteEngineActivity() {
        condition.lock()
        lastEngineActivityAt = ProcessInfo.processInfo.systemUptime
        condition.unlock()
    }

    /// 在 writerQueue（引擎创建后）启动停滞看门狗；每秒检查一次引擎读写活性。
    private func startStallWatchdog() {
        condition.lock()
        lastEngineActivityAt = ProcessInfo.processInfo.systemUptime
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "macxterm.zmodem.auto.stall", qos: .utility))
        stallWatchdog = timer
        condition.unlock()
        timer.schedule(deadline: .now() + stallTimeout, repeating: 1)
        timer.setEventHandler { [weak self] in self?.stallWatchdogTick() }
        timer.resume()
    }

    private func stallWatchdogTick() {
        condition.lock()
        guard !finished && !cancelled && !stallTimedOut && !readerDone, let target = engine else {
            condition.unlock()
            return
        }
        let idle = ProcessInfo.processInfo.systemUptime - lastEngineActivityAt
        guard idle > stallTimeout else {
            condition.unlock()
            return
        }
        stallTimedOut = true
        let cancelTarget = takeEngineCancelLocked(target)
        condition.broadcast()
        condition.unlock()
        cancelTarget?.cancel()
    }

    static func defaultReceiveDirectory(fileManager: FileManager = .default,
                                         environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        if let override = environment["MACXTERM_ZMODEM_DIR"], !override.isEmpty, override.hasPrefix("/") {
            return try prepareReceiveDirectory(URL(fileURLWithPath: override), fileManager: fileManager)
        }
        let downloads = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        let directory = downloads.appendingPathComponent("MacXterm ZModem", isDirectory: true)
        return try prepareReceiveDirectory(directory, fileManager: fileManager)
    }

    /// 接收目录只接受真实目录：最终路径为符号链接时拒绝，缺失部分逐级以 0700 创建，已存在的专用目录尽力收紧为 0700。
    private static func prepareReceiveDirectory(_ directory: URL, fileManager: FileManager) throws -> URL {
        guard directory.isFileURL, !directory.path.utf8.contains(0), directory.path.hasPrefix("/") else {
            throw ZModemError.invalidPath(directory)
        }
        let path = directory.path
        var info = stat()
        if lstat(path, &info) == 0 {
            let type = info.st_mode & S_IFMT
            guard type == S_IFDIR else { throw ZModemError.invalidPath(directory) }
            guard let real = realpath(path, nil) else { throw ZModemError.invalidPath(directory) }
            let canonical = URL(fileURLWithPath: String(cString: real), isDirectory: true)
            free(real)
            guard !protectedReceiveDirectories.contains(canonical.path) else {
                throw ZModemError.invalidPath(directory)
            }
            // 专用接收目录即使已存在也尽力收紧为仅属主可访问；失败不阻止传输（文件本身仍为 0600）。
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: canonical.path)
            return canonical
        }
        guard errno == ENOENT else { throw ZModemError.invalidPath(directory) }

        // 找到最近的存在祖先并解析系统级别名（如 /var -> /private/var），再逐级创建缺失部分。
        var ancestor = directory
        var missing: [String] = []
        while true {
            if lstat(ancestor.path, &info) == 0 {
                let type = info.st_mode & S_IFMT
                if type == S_IFLNK {
                    // 系统别名（/var、/tmp）允许作为祖先，由 realpath 解析为真实目录。
                    guard let resolved = realpath(ancestor.path, nil) else { throw ZModemError.invalidPath(directory) }
                    let resolvedURL = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
                    free(resolved)
                    ancestor = resolvedURL
                    break
                }
                guard type == S_IFDIR else { throw ZModemError.invalidPath(directory) }
                break
            }
            guard errno == ENOENT else { throw ZModemError.invalidPath(directory) }
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { throw ZModemError.invalidPath(directory) }
            missing.insert(ancestor.lastPathComponent, at: 0)
            ancestor = parent
        }
        guard let realAncestor = realpath(ancestor.path, nil) else { throw ZModemError.invalidPath(directory) }
        var current = URL(fileURLWithPath: String(cString: realAncestor), isDirectory: true)
        free(realAncestor)
        for (offset, component) in missing.enumerated() {
            current.appendPathComponent(component, isDirectory: true)
            if mkdir(current.path, 0o700) == 0 {
                try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: current.path)
                continue
            }
            guard errno == EEXIST else { throw ZModemError.invalidPath(directory) }
            var created = stat()
            guard lstat(current.path, &created) == 0, (created.st_mode & S_IFMT) == S_IFDIR else {
                throw ZModemError.invalidPath(directory)
            }
            if offset == missing.count - 1 {
                try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: current.path)
            }
        }
        guard !protectedReceiveDirectories.contains(current.path) else {
            throw ZModemError.invalidPath(directory)
        }
        return current
    }

    private static let protectedReceiveDirectories: Set<String> = [
        "/", "/System", "/Library", "/Applications", "/Users", "/private", "/private/tmp", "/private/var",
        "/tmp", "/var", "/usr", "/bin", "/sbin", "/opt", "/etc", "/dev", "/cores"
    ]

    static func describe(_ error: Error) -> String {
        if let error = error as? ZModemAutoError {
            return error.errorDescription ?? "没有待发送文件"
        }
        if let error = error as? ZModemError {
            return error.errorDescription ?? String(describing: error)
        }
        if let error = error as? POSIXError {
            switch error.code {
            case .EEXIST: return "目标目录已有同名文件，未覆盖"
            case .EPIPE: return "对端已关闭连接"
            case .EACCES, .EPERM: return "没有权限访问文件或目录"
            default: return "系统错误（\(error.code.rawValue)）"
            }
        }
        if let error = error as? CocoaError {
            if error.code == .fileWriteFileExists { return "目标目录已有同名文件，未覆盖" }
            return error.localizedDescription
        }
        return error.localizedDescription
    }

    /// 引擎启动成功后消费的授权不再归还；启动前失败/取消则归还，供用户修复后重试。
    private func commitOrRestoreAuthorization() {
        condition.lock()
        let authorization = consumedSendAuthorization
        let committed = sendAuthorizationCommitted
        consumedSendAuthorization = nil
        condition.unlock()
        guard let authorization else { return }
        if !committed {
            configuration.restoreSendAuthorization?(authorization)
        }
    }

    private var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    private func run() {
        if isCancelled {
            complete(.cancelled(reason: nil))
            return
        }
        let transferDirection: ZModemTransfer.Direction
        do {
            switch direction {
            case .receive:
                transferDirection = .receive(into: try configuration.receiveDirectory())
            case .send:
                let file: URL
                if let injected = configuration.pendingSendFile() {
                    file = injected
                } else if let authorize = configuration.sendAuthorization {
                    guard let authorization = authorize() else {
                        if let candidate = configuration.sendCandidate?() {
                            let size = (try? FileManager.default.attributesOfItem(atPath: candidate.path)[.size] as? NSNumber)?.intValue
                            throw ZModemAutoError.needsSendConfirmation(file: candidate, size: size)
                        }
                        throw ZModemAutoError.noSendFile
                    }
                    guard !authorization.isExpired,
                          FileManager.default.fileExists(atPath: authorization.file.path) else {
                        throw ZModemAutoError.sendAuthorizationExpired
                    }
                    file = authorization.file
                    condition.lock()
                    consumedSendAuthorization = authorization
                    sendAuthorizationResolved = true
                    condition.unlock()
                } else {
                    throw ZModemAutoError.noSendFile
                }
                transferDirection = .send(file)
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue
                condition.lock()
                expectedTransferBytes = size
                condition.unlock()
            }
            if isCancelled {
                complete(.cancelled(reason: nil))
                return
            }
        } catch {
            failBeforeEngine(error)
            return
        }

        let newEngine: any ZModemEngine
        do {
            newEngine = try configuration.makeEngine(transferDirection)
        } catch {
            failBeforeEngine(error)
            return
        }
        condition.lock()
        let wasCancelled = cancelled
        var authorizationToCommit: ZModemSendAuthorization?
        if !wasCancelled {
            engine = newEngine
            if sendAuthorizationResolved, let authorization = consumedSendAuthorization {
                sendAuthorizationCommitted = true
                authorizationToCommit = authorization
            }
        }
        condition.unlock()
        // 用户提供的消费回调必须在锁外执行，避免与 ZModemSendSourceStore 的锁形成交叉持锁。
        if let authorizationToCommit { configuration.commitSendAuthorization?(authorizationToCommit) }
        if wasCancelled {
            condition.lock()
            let target = takeEngineCancelLocked(newEngine)
            condition.unlock()
            target?.cancel()
            finalize(engine: newEngine, wasCancelled: true)
            return
        }

        // 先启动读端持续排空 lrzsz 的输出，再写入对端数据，避免大块写入时管道互相填满。
        startStallWatchdog()
        readerQueue.async { [self] in readLoop(engine: newEngine) }
        drainLoop(engine: newEngine)
        waitForReader(engine: newEngine)
        finalize(engine: newEngine, wasCancelled: isCancelled)
    }

    private func drainLoop(engine: any ZModemEngine) {
        while true {
            condition.lock()
            while !cancelled && !readerDone && pending.isEmpty { condition.wait() }
            if cancelled || readerDone {
                condition.unlock()
                return
            }
            let chunk = pending.removeFirst()
            condition.unlock()
            do {
                try engine.writeFromPeer(chunk)
                recordProgress(received: chunk.count)
                noteEngineActivity()
            } catch {
                // 本地进程可能已成功退出，写端 EPIPE 不应盖过 finish 的退出状态。
                return
            }
        }
    }

    private func readLoop(engine: any ZModemEngine) {
        while true {
            if isCancelled { break }
            do {
                guard let chunk = try engine.readForPeer() else { break }
                if !chunk.isEmpty {
                    recordProgress(sent: chunk.count)
                    noteEngineActivity()
                    deliverToPeer(chunk)
                }
            } catch {
                let wasCancelled = isCancelled
                if !wasCancelled {
                    condition.lock()
                    let target = takeEngineCancelLocked(engine)
                    condition.unlock()
                    target?.cancel()
                }
                markReaderDone(error: wasCancelled ? nil : error)
                return
            }
        }
        markReaderDone(error: nil)
    }

    /// 合并高频读写为至多每 progressInterval 一次主线程回调；完成时由 complete 再投递最终快照。
    private func recordProgress(sent: Int = 0, received: Int = 0) {
        var delay: TimeInterval?
        condition.lock()
        bytesSentToPeer += sent
        bytesReceivedFromPeer += received
        if !progressScheduled && !finished {
            let now = ProcessInfo.processInfo.systemUptime
            delay = max(0, progressInterval - (now - lastProgressDelivery))
            progressScheduled = true
        }
        condition.unlock()
        guard let delay else { return }
        if delay <= 0 {
            DispatchQueue.main.async { [weak self] in self?.flushProgress() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.flushProgress() }
        }
    }

    private func flushProgress() {
        condition.lock()
        progressScheduled = false
        if finished {
            condition.unlock()
            return
        }
        let snapshot = ZModemProgress(bytesSentToPeer: bytesSentToPeer, bytesReceivedFromPeer: bytesReceivedFromPeer,
                                      expectedBytes: expectedTransferBytes)
        lastProgressDelivery = ProcessInfo.processInfo.systemUptime
        condition.unlock()
        onProgress?(snapshot)
    }

    private func deliverToPeer(_ data: Data) {
        guard !isCancelled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isCancelled else { return }
            self.onOutput(data)
        }
    }

    private func markReaderDone(error: Error?) {
        condition.lock()
        if let error, readError == nil { readError = error }
        readerDone = true
        condition.broadcast()
        condition.unlock()
    }

    private func waitForReader(engine: any ZModemEngine) {
        var attempts = 0
        condition.lock()
        while !readerDone {
            let timeout: TimeInterval = cancelled ? 2.0 : 5.0
            if condition.wait(until: Date(timeIntervalSinceNow: timeout)) || readerDone { continue }
            attempts += 1
            let target = takeEngineCancelLocked(engine)
            condition.unlock()
            target?.cancel()
            condition.lock()
            if attempts >= 3, !readerDone { break }
        }
        condition.unlock()
    }

    private func finalize(engine: any ZModemEngine, wasCancelled: Bool) {
        commitOrRestoreAuthorization()
        condition.lock()
        finalizing = true
        let shouldCancel = wasCancelled || cancelled
        let stalled = stallTimedOut
        let cancelTarget = shouldCancel ? takeEngineCancelLocked(self.engine ?? engine) : nil
        let failureBeforeEOF = readError
        condition.unlock()

        if shouldCancel {
            cancelTarget?.cancel()
            _ = try? engine.finish()
            complete(.cancelled(reason: nil))
            return
        }
        if stalled {
            // 停滞看门狗已终止引擎：回收进程后以停滞失败收尾，不再等待可能的正常退出。
            _ = try? engine.finish()
            complete(.failed(reason: "传输停滞超时：超过 \(Int(stallTimeout)) 秒没有数据往来"))
            return
        }
        do {
            let files = try engine.finish()
            if let failureBeforeEOF {
                complete(.failed(reason: Self.describe(failureBeforeEOF)), notifyPeerAbort: true)
            } else {
                complete(.completed(files: files))
            }
        } catch {
            if let failureBeforeEOF {
                complete(.failed(reason: Self.describe(failureBeforeEOF)), notifyPeerAbort: true)
            } else {
                complete(.failed(reason: Self.describe(error)))
            }
        }
    }

    private func failBeforeEngine(_ error: Error) {
        commitOrRestoreAuthorization()
        if isCancelled {
            complete(.cancelled(reason: nil))
        } else if case ZModemAutoError.noSendFile = error {
            complete(.cancelled(reason: "没有待发送文件"), notifyPeerAbort: true)
        } else if case ZModemAutoError.needsSendConfirmation(let file, let size) = error {
            complete(.needsSendConfirmation(file: file, size: size))
        } else if case ZModemAutoError.sendAuthorizationExpired = error {
            complete(.cancelled(reason: "发送授权已过期，请重新选择文件或确认"), notifyPeerAbort: true)
        } else {
            complete(.failed(reason: Self.describe(error)), notifyPeerAbort: true)
        }
    }

    private func complete(_ outcome: ZModemAutoOutcome, notifyPeerAbort: Bool = false) {
        condition.lock()
        if finished {
            condition.unlock()
            return
        }
        finished = true
        // NSLock 不可重入：锁内只取出看门狗引用并清空，取消必须在解锁之后执行。
        let watchdog = stallWatchdog
        stallWatchdog = nil
        let sendAbort = notifyPeerAbort && !cancelled
        let finalProgress = ZModemProgress(bytesSentToPeer: bytesSentToPeer, bytesReceivedFromPeer: bytesReceivedFromPeer,
                                           expectedBytes: expectedTransferBytes)
        let hasProgress = bytesSentToPeer > 0 || bytesReceivedFromPeer > 0
        condition.unlock()
        watchdog?.cancel()
        if sendAbort {
            DispatchQueue.main.async { [weak self] in
                self?.onOutput(Self.abortSequence)
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // 最终快照先于结果投递，视图可在结果文案覆盖前拿到完整字节数。
            if hasProgress { self.onProgress?(finalProgress) }
            self.onCompletion(outcome)
        }
    }
}
