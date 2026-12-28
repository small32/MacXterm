import Foundation

/// 串口原始字节通道的 ZModem 自动接管桥：复用终端视图的引导头路由、出站尾帧闸门与尾包过滤策略，
/// 只把非协议文本交给串口面板显示，不把二进制 ZMODEM 帧写成 UTF-8 文本。
final class ZModemSerialBridge {
    private let writeToSerial: (Data) -> Bool
    private let onTerminal: (Data) -> Void
    private let onStatus: (String) -> Void
    private var configuration: ZModemAutoConfiguration
    private var now: () -> TimeInterval

    private var router = ZModemStreamRouter()
    private var scanner = ZModemInboundTerminationScanner()
    private var outboundGate = ZModemOutboundTailGate(direction: .receive)
    private var activeSession: ZModemAutoSession?
    private var activeID: UInt64 = 0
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

    var isTransferActive: Bool { activeSession != nil }
    var isFilteringTail: Bool { tailDeadline != nil }

    func updateConfiguration(_ configuration: ZModemAutoConfiguration) {
        self.configuration = configuration
    }

    func accept(_ data: Data) {
        guard !data.isEmpty else { return }
        if tailDeadline != nil, now() >= tailDeadline! {
            tailDeadline = nil
            handle(router.expireTail(at: now()))
        }
        if tailDeadline != nil {
            let events = router.consume(data, at: now())
            handle(events)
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
            if scanned.newlyTerminated { outboundGate.markPeerDone() }
            if !scanned.after.isEmpty { postPeerData.append(scanned.after) }
            return
        }
        handle(router.consume(data, at: now()))
    }

    /// 主动驱动尾包过滤窗到期（串口无终端 DispatchWorkItem 时由定时调用）。
    func expireTailIfNeeded() {
        guard let deadline = tailDeadline, now() >= deadline else { return }
        tailDeadline = nil
        handle(router.expireTail(at: now()))
    }

    private func handle(_ events: [ZModemStreamEvent]) {
        for event in events {
            switch event {
            case .terminal(let bytes):
                onTerminal(ZModemKnownOutput.cleaning(bytes))
            case .begin(let direction, let bytes):
                begin(direction: direction, data: bytes)
            case .transfer(let bytes):
                activeSession?.enqueueFromPeer(bytes)
            }
        }
    }

    private func begin(direction: ZModemDirection, data: Data) {
        cancelActive(notifyPeer: false)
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
                guard let self, self.activeID == id else { return }
                let filtered = self.outboundGate.consume(bytes)
                if !filtered.isEmpty { _ = self.writeToSerial(filtered) }
            },
            onCompletion: { [weak self] outcome in
                guard let self, self.activeID == id else { return }
                self.finish(outcome, direction: direction)
            },
            onProgress: nil
        )
        activeSession = session
        activeID = id
        onStatus(direction == .receive ? "ZModem 串口正在接收…" : "ZModem 串口正在发送…")
        session.enqueueFromPeer(data)
        session.start()
    }

    private func finish(_ outcome: ZModemAutoOutcome, direction: ZModemDirection) {
        activeSession = nil
        activeID = 0
        let completed: Bool
        if case .completed = outcome { completed = true } else { completed = false }
        let context: ZModemTailContext
        switch direction {
        case .receive: context = completed ? .receiveCompleted : .receiveInterrupted
        case .send: context = completed ? .sendCompleted : .sendInterrupted
        }
        router.beginTailFilter(at: now(), timing: ZModemTailTiming.default, context: context)
        if !postPeerData.isEmpty {
            let cleaned = ZModemInboundTerminationScanner.trimmingLeadingProtocolTail(postPeerData)
            postPeerData.removeAll(keepingCapacity: false)
            handle(router.consume(cleaned, at: now()))
        }
        tailDeadline = router.tailDeadline

        switch outcome {
        case .completed(let files):
            onStatus(direction == .receive
                     ? "ZModem 串口接收完成：\(files.count) 个文件"
                     : "ZModem 串口发送完成")
        case .cancelled(let reason):
            onStatus(reason.map { "ZModem 串口已取消：\($0)" } ?? "ZModem 串口传输已取消")
        case .failed(let reason):
            onStatus("ZModem 串口传输失败：\(reason)")
        case .needsSendConfirmation:
            onStatus("ZModem 串口已取消：远端请求发送文件，但未选择待发送文件")
        }
    }

    private func cancelActive(notifyPeer: Bool) {
        guard activeSession != nil else { return }
        if notifyPeer, !outboundGate.peerDone {
            _ = writeToSerial(ZModemAutoSession.abortSequence)
        }
        activeSession?.cancel()
        activeSession = nil
        activeID = 0
        postPeerData.removeAll(keepingCapacity: false)
        outboundGate = ZModemOutboundTailGate(direction: .receive)
        scanner.reset()
    }

    func cancel() {
        cancelActive(notifyPeer: true)
        tailDeadline = nil
        router.reset()
    }
}
