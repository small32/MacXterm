import Foundation

enum ZModemAutoError: LocalizedError, Equatable {
    case noSendFile

    var errorDescription: String? {
        switch self {
        case .noSendFile: return "没有待发送文件"
        }
    }
}

enum ZModemAutoOutcome: Equatable {
    case completed(files: [URL])
    case cancelled(reason: String?)
    case failed(reason: String)
}

/// 自动会话依赖的最小引擎接口，生产环境由 ZModemTransfer 实现，测试可注入阻塞式假引擎。
protocol ZModemEngine: AnyObject, Sendable {
    func writeFromPeer(_ data: Data) throws
    func readForPeer() throws -> Data?
    func cancel()
    func finish() throws -> [URL]
}

// 读、写、取消由会话分置不同队列，引擎自身只接触各自的管道端或进程信号。
extension ZModemTransfer: ZModemEngine, @unchecked Sendable {}

struct ZModemAutoConfiguration {
    /// 接收时解析落盘目录，在后台队列调用；默认按需创建 ~/Downloads/MacXterm ZModem。
    var receiveDirectory: () throws -> URL
    /// 远端 rz 发出 B01 时调用；默认没有待发送文件，需要宿主注入最近选择或显式排队的文件。
    var pendingSendFile: () -> URL?
    /// 在后台队列创建真实或假引擎。
    var makeEngine: (ZModemTransfer.Direction) throws -> any ZModemEngine

    init(receiveDirectory: @escaping () throws -> URL = { try ZModemAutoSession.defaultReceiveDirectory() },
         pendingSendFile: @escaping () -> URL? = { nil },
         makeEngine: @escaping (ZModemTransfer.Direction) throws -> any ZModemEngine = { try ZModemTransfer($0) }) {
        self.receiveDirectory = receiveDirectory
        self.pendingSendFile = pendingSendFile
        self.makeEngine = makeEngine
    }
}

/// 自动接管的驱动会话：writerQueue 负责建引擎与阻塞写，readerQueue 负责阻塞读；
/// 两者都不占用主线程，取消通过终止引擎让阻塞的管道调用返回。
final class ZModemAutoSession: @unchecked Sendable {
    static let abortSequence = Data(repeating: 0x18, count: 5)

    private let direction: ZModemDirection
    private let configuration: ZModemAutoConfiguration
    private let onOutput: (Data) -> Void
    private let onCompletion: (ZModemAutoOutcome) -> Void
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

    init(direction: ZModemDirection,
         configuration: ZModemAutoConfiguration,
         onOutput: @escaping (Data) -> Void,
         onCompletion: @escaping (ZModemAutoOutcome) -> Void) {
        self.direction = direction
        self.configuration = configuration
        self.onOutput = onOutput
        self.onCompletion = onCompletion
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
        condition.broadcast()
        condition.unlock()
        activeEngine?.cancel()
    }

    static func defaultReceiveDirectory(fileManager: FileManager = .default) throws -> URL {
        let downloads = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        let directory = downloads.appendingPathComponent("MacXterm ZModem", isDirectory: true)
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            let attributes = try fileManager.attributesOfItem(atPath: directory.path)
            guard isDirectory.boolValue,
                  attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw ZModemError.invalidPath(directory)
            }
            // 专用接收目录即使已存在也尽力收紧为仅属主可访问；失败不阻止传输（文件本身仍为 0600）。
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            return directory
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        return directory
    }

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
                guard let file = configuration.pendingSendFile() else { throw ZModemAutoError.noSendFile }
                transferDirection = .send(file)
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
        if !wasCancelled { engine = newEngine }
        condition.unlock()
        if wasCancelled {
            newEngine.cancel()
            finalize(engine: newEngine, wasCancelled: true)
            return
        }

        // 先启动读端持续排空 lrzsz 的输出，再写入对端数据，避免大块写入时管道互相填满。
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
                if !chunk.isEmpty { deliverToPeer(chunk) }
            } catch {
                let wasCancelled = isCancelled
                if !wasCancelled { engine.cancel() }
                markReaderDone(error: wasCancelled ? nil : error)
                return
            }
        }
        markReaderDone(error: nil)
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
            if condition.wait(until: Date(timeIntervalSinceNow: timeout)) { continue }
            attempts += 1
            condition.unlock()
            engine.cancel()
            condition.lock()
            if attempts >= 3, !readerDone { break }
        }
        condition.unlock()
    }

    private func finalize(engine: any ZModemEngine, wasCancelled: Bool) {
        condition.lock()
        finalizing = true
        let shouldCancel = wasCancelled || cancelled
        let failureBeforeEOF = readError
        condition.unlock()

        if shouldCancel {
            engine.cancel()
            _ = try? engine.finish()
            complete(.cancelled(reason: nil))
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
        if isCancelled {
            complete(.cancelled(reason: nil))
        } else if case ZModemAutoError.noSendFile = error {
            complete(.cancelled(reason: "没有待发送文件"), notifyPeerAbort: true)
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
        let sendAbort = notifyPeerAbort && !cancelled
        condition.unlock()
        if sendAbort {
            DispatchQueue.main.async { [weak self] in
                self?.onOutput(Self.abortSequence)
            }
        }
        DispatchQueue.main.async { [weak self] in
            self?.onCompletion(outcome)
        }
    }
}
