import Foundation

/// 串口原始字节通道的 ZModem 自动接管桥：复用终端视图的引导头路由、出站尾帧闸门与尾包过滤策略，
/// 只把非协议文本交给串口面板显示，不把二进制 ZMODEM 帧写成 UTF-8 文本。
///
/// 线程模型：全部状态变更经内部锁串行化（accept/expireTailIfNeeded/cancel/noteTransportWriteFailure
/// 可从任意线程调用）；用户回调（onTerminal/onStatus/writeToSerial）一律在锁外投递，避免重入死锁。
/// 注入闭包自身的线程安全由调用方保证（生产路径均在主线程调用）。
final class ZModemSerialBridge: @unchecked Sendable {
    private let writeToSerial: (Data) -> Bool
    private let onTerminal: (Data) -> Void
    private let onStatus: (String) -> Void
    private var configuration: ZModemAutoConfiguration
    private var now: () -> TimeInterval

    private let lock = NSLock()
    private var router = ZModemStreamRouter()
    private var scanner = ZModemInboundTerminationScanner()
    private var outboundGate = ZModemOutboundTailGate(direction: .receive)
    private var activeSession: ZModemAutoSession?
    private var activeID: UInt64 = 0
    private var activeDirection: ZModemDirection?
    private var tailDeadline: TimeInterval?
    private var postPeerData = Data()
    private var nextID: UInt64 = 0

    init(writeToSerial: @escaping (Data) -> Bool,
         onTerminal: @escaping (Data) -> Void,
         onStatus: @escaping (String) -> Void,
         configuration: ZModemAutoConfiguration = ZModemAutoConfiguration(),
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.writeToSerial = writeToSerial
        self.onTerminal = onTerminal
        self.onStatus = onStatus
        self.configuration = configuration
        self.now = now
    }

    var isTransferActive: Bool { lock.withLock { activeSession != nil } }
    var isFilteringTail: Bool { lock.withLock { tailDeadline != nil } }

    func updateConfiguration(_ configuration: ZModemAutoConfiguration) {
        lock.withLock { self.configuration = configuration }
    }

    func accept(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        var deferred: [() -> Void] = []
        acceptLocked(data, deferred: &deferred)
        lock.unlock()
        for action in deferred { action() }
    }

    /// 主动驱动尾包过滤窗到期（串口无终端 DispatchWorkItem 时由定时调用）。
    func expireTailIfNeeded() {
        lock.lock()
        var deferred: [() -> Void] = []
        guard let deadline = tailDeadline, now() >= deadline else {
            lock.unlock()
            return
        }
        tailDeadline = nil
        handleLocked(router.expireTail(at: now()), deferred: &deferred)
        lock.unlock()
        for action in deferred { action() }
    }

    /// 串口写入失败（背压超时/端口关闭）时中止当前会话：继续等待只会让对端空转到超时。
    func noteTransportWriteFailure() {
        lock.lock()
        guard activeSession != nil else {
            lock.unlock()
            return
        }
        var deferred: [() -> Void] = []
        cancelActiveLocked(notifyPeer: false, deferred: &deferred)
        lock.unlock()
        for action in deferred { action() }
        onStatus("ZModem 串口传输失败：串口写入失败或超时")
    }

    // MARK: - Locked internals

    private func acceptLocked(_ data: Data, deferred: inout [() -> Void]) {
        if tailDeadline != nil, now() >= tailDeadline! {
            tailDeadline = nil
            handleLocked(router.expireTail(at: now()), deferred: &deferred)
        }
        if tailDeadline != nil {
            let events = router.consume(data, at: now())
            handleLocked(events, deferred: &deferred)
            tailDeadline = router.tailDeadline
            if tailDeadline == nil { router.reset() }
            return
        }
        if let activeSession {
            if outboundGate.peerDone {
                postPeerData.append(data)
                activeSession.enqueueFromPeer(data)
                return
            }
            let scanned = scanner.consume(data)
            if !scanned.forward.isEmpty { activeSession.enqueueFromPeer(scanned.forward) }
            if scanned.newlyTerminated {
                outboundGate.markPeerDone()
                scheduleReceiveGraceShutdownLocked(session: activeSession, id: activeID)
            }
            if !scanned.after.isEmpty { postPeerData.append(scanned.after) }
            return
        }
        handleLocked(router.consume(data, at: now()), deferred: &deferred)
    }

    /// 对端 ZFIN 已收但本地引擎迟迟没有再输出最终 ZFIN 应答时，1 秒后仍提前关闭引擎输入兜底收尾。
    private func scheduleReceiveGraceShutdownLocked(session: ZModemAutoSession, id: UInt64) {
        guard activeDirection == .receive else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillCurrent = self.activeID == id && self.activeSession != nil
            let target = self.activeSession
            self.lock.unlock()
            guard stillCurrent, let target else { return }
            target.requestEarlyEngineShutdown()
        }
    }

    private func handleLocked(_ events: [ZModemStreamEvent], deferred: inout [() -> Void]) {
        for event in events {
            switch event {
            case .terminal(let bytes):
                let cleaned = ZModemKnownOutput.cleaning(bytes)
                deferred.append { [weak self] in self?.onTerminal(cleaned) }
            case .begin(let direction, let bytes):
                beginLocked(direction: direction, data: bytes, deferred: &deferred)
            case .transfer(let bytes):
                activeSession?.enqueueFromPeer(bytes)
            }
        }
    }

    private func beginLocked(direction: ZModemDirection, data: Data, deferred: inout [() -> Void]) {
        cancelActiveLocked(notifyPeer: false, deferred: &deferred)
        nextID &+= 1
        let id = nextID
        router.reset()
        scanner.reset()
        outboundGate = ZModemOutboundTailGate(direction: direction)
        postPeerData.removeAll(keepingCapacity: false)
        tailDeadline = nil
        let session = ZModemAutoSession(
            direction: direction,
            configuration: configuration,
            onOutput: { [weak self] bytes in
                guard let self else { return }
                self.lock.lock()
                guard self.activeID == id, let session = self.activeSession else {
                    self.lock.unlock()
                    return
                }
                let filtered = self.outboundGate.consume(bytes)
                let protocolComplete = direction == .receive
                    && self.outboundGate.peerDone && self.outboundGate.closed
                self.lock.unlock()
                if !filtered.isEmpty {
                    guard self.writeToSerial(filtered) else {
                        self.noteTransportWriteFailure()
                        return
                    }
                }
                if protocolComplete { session.requestEarlyEngineShutdown() }
            },
            onCompletion: { [weak self] outcome in
                guard let self else { return }
                self.lock.lock()
                guard self.activeID == id else {
                    self.lock.unlock()
                    return
                }
                let actions = self.finishLocked(outcome, direction: direction)
                self.lock.unlock()
                for action in actions { action() }
            },
            onProgress: nil
        )
        activeSession = session
        activeID = id
        activeDirection = direction
        let statusText = direction == .receive ? "ZModem 串口正在接收…" : "ZModem 串口正在发送…"
        deferred.append { [weak self] in self?.onStatus(statusText) }
        session.enqueueFromPeer(data)
        session.start()
    }

    private func finishLocked(_ outcome: ZModemAutoOutcome, direction: ZModemDirection) -> [() -> Void] {
        var deferred: [() -> Void] = []
        activeSession = nil
        activeID = 0
        activeDirection = nil
        let completed: Bool
        if case .completed = outcome { completed = true } else { completed = false }
        let context: ZModemTailContext
        switch direction {
        case .receive: context = completed ? .receiveCompleted : .receiveInterrupted
        case .send: context = completed ? .sendCompleted : .sendInterrupted
        }
        router.beginTailFilter(at: now(), timing: ZModemTailTiming.default, context: context)
        var replayEvents: [ZModemStreamEvent] = []
        if !postPeerData.isEmpty {
            let cleaned = ZModemInboundTerminationScanner.trimmingLeadingProtocolTail(postPeerData)
            postPeerData.removeAll(keepingCapacity: false)
            replayEvents = router.consume(cleaned, at: now())
        }
        tailDeadline = router.tailDeadline
        handleLocked(replayEvents, deferred: &deferred)

        let statusText: String
        switch outcome {
        case .completed(let files):
            statusText = direction == .receive
                ? "ZModem 串口接收完成：\(files.count) 个文件"
                : "ZModem 串口发送完成"
        case .cancelled(let reason):
            statusText = reason.map { "ZModem 串口已取消：\($0)" } ?? "ZModem 串口传输已取消"
        case .failed(let reason):
            statusText = "ZModem 串口传输失败：\(reason)"
        case .needsSendConfirmation:
            statusText = "ZModem 串口已取消：远端请求发送文件，但未选择待发送文件"
        }
        deferred.append { [weak self] in self?.onStatus(statusText) }
        return deferred
    }

    private func cancelActiveLocked(notifyPeer: Bool, deferred: inout [() -> Void]) {
        guard activeSession != nil else { return }
        if notifyPeer, !outboundGate.peerDone {
            let abort = ZModemAutoSession.abortSequence
            deferred.append { [weak self] in _ = self?.writeToSerial(abort) }
        }
        activeSession?.cancel()
        activeSession = nil
        activeID = 0
        activeDirection = nil
        postPeerData.removeAll(keepingCapacity: false)
        outboundGate = ZModemOutboundTailGate(direction: .receive)
        scanner.reset()
    }

    func cancel() {
        lock.lock()
        var deferred: [() -> Void] = []
        cancelActiveLocked(notifyPeer: true, deferred: &deferred)
        tailDeadline = nil
        router.reset()
        lock.unlock()
        for action in deferred { action() }
    }
}