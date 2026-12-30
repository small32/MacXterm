import AppKit

public final class MXTerminalView: NSView {
    public let paneID: UUID
    public static let zModemStatusDidChange = Notification.Name("MXTerminalView.zModemStatusDidChange")
    public let screen = TermScreen(cols: 120, rows: 32)
    public var onInput: ((Data) -> Void)?
    var onFocus: (() -> Void)?
    public var onResize: ((UInt16, UInt16) -> Void)?
    public var onZModemStatus: ((String) -> Void)?
    public private(set) var selectedText: String = ""
    public private(set) var zModemStatusText: String?
    public private(set) var zModemLastReceivedFiles: [URL] = []
    /// 以主传输文件为中心的进度文本（接收为本地已接收字节/文件名，发送为本地已发送字节/文件大小）。
    public private(set) var zModemProgressText: String?
    public private(set) var zModemBytesSent: Int = 0
    public private(set) var zModemBytesReceived: Int = 0
    /// 当前或最近一次传输的展示快照：方向、文件、已传字节、期望大小、状态，供状态栏与完成提示使用。
    public private(set) var zModemSummary: ZModemTransferSummary?
    public var isZModemTransferActive: Bool { activeZModem != nil }
    public var isZModemTailFiltering: Bool { zModemRouter.isFilteringTail }
    /// 等待用户确认的远端发送请求（未启动引擎、未写入任何数据）；确认后由宿主授权并调用 `approvePendingZModemSend`。
    public private(set) var pendingZModemSendRequest: ZModemSendRequest?
    var zModemConfiguration = ZModemAutoConfiguration()
    /// 尾包过滤窗与时钟可注入，便于确定性地测试跨块与超时行为。
    var zModemTailTiming = ZModemTailTiming.default
    var zModemNow: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// SSH 退出/断线后先给队列中已到达的尾包和本地引擎一个短暂排空期，再取消未完成的会话。
    var zModemDisconnectGrace: TimeInterval = 0.4
    private var zModemTailWorkItem: DispatchWorkItem?
    private var zModemTailGeneration: UInt64 = 0
    private var zModemTransportLossWorkItem: DispatchWorkItem?
    private var zModemTransportLossGeneration: UInt64 = 0
    private struct ActiveZModem {
        let id: UInt64
        let direction: ZModemDirection
        let session: ZModemAutoSession
        let fileName: String?
        let expectedBytes: Int?
        let destination: String

        func summary(phase: ZModemTransferPhase, transferred: Int) -> ZModemTransferSummary {
            ZModemTransferSummary(direction: direction, fileName: fileName,
                                  transferredBytes: transferred, expectedBytes: expectedBytes,
                                  destination: destination, phase: phase)
        }
    }
    /// 最近一次已结束传输的文件路径，供“在 Finder 中显示”与完成提示定位。
    public private(set) var zModemLastCompletedFiles: [URL] = []
    private(set) var zModemSourceFile: URL?
    private var activeZModem: ActiveZModem?
    private var zModemInboundScanner = ZModemInboundTerminationScanner()
    private var zModemKnownOutputPending = ZModemKnownOutputPending()
    private var zModemOutboundGate = ZModemOutboundTailGate(direction: .receive)
    /// 对端 ZFIN 之后到达的入站字节（shell 提示符、可能的迟到尾包/下一轮命令输出）；会话结束时经尾包过滤窗回放。
    private var pendingZModemPostPeerData = Data()
    /// 仅本窗格的自动发送配置（接收/发送共用）。测试可直接注入 `zModemConfiguration`。
    var zModemPaneID: UUID?
    var zModemDestination: () -> String = { "本地终端" }
    var zModemSendCandidate: (() -> URL?)?
    var zModemSendAuthorization: (() -> ZModemSendAuthorization?)?
    var zModemCommitSendAuthorization: ((ZModemSendAuthorization) -> Void)?
    var zModemRestoreSendAuthorization: ((ZModemSendAuthorization) -> Void)?
    var zModemConfirmationPresenter: ((ZModemSendRequest) -> Void)?
    /// 宿主收到用户同意后：写入一次性授权并重放挂起的 B01 引导头（由视图提供）。
    var zModemOnUserApproval: ((ZModemSendRequest, TimeInterval) -> Void)?
    private var nextZModemID: UInt64 = 0
    private var zModemRouter = ZModemStreamRouter()
    private var lastCols = 0
    private var lastRows = 0
    private struct CellPosition {
        var row: Int
        var col: Int
    }
    private struct SelectionRange {
        var startRow: Int
        var startCol: Int
        var endRow: Int
        var endCol: Int
    }
    private var selectionAnchor: CellPosition?
    private var selectionHead: CellPosition?

    public init(paneID: UUID) {
        self.paneID = paneID
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = MXTheme.palette.terminal.cgColor
        screen.onClipboardWrite = { PtySession.setClipboardText($0) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
    deinit {
        zModemTailWorkItem?.cancel()
        zModemTransportLossWorkItem?.cancel()
        activeZModem?.session.cancel()
    }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }

    public override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        onFocus?()
        return true
    }

    public override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil { abortZModemForTeardown() }
        super.viewWillMove(toSuperview: newSuperview)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { abortZModemForTeardown() }
        super.viewWillMove(toWindow: newWindow)
    }

    private var terminalCharWidth: CGFloat {
        max(("M" as NSString).size(withAttributes: [.font: MXTheme.terminalFont]).width, 1)
    }

    public func feed(_ data: Data) {
        if zModemRouter.isFilteringTail {
            let events = zModemRouter.consume(data, at: zModemNow())
            handleZModemEvents(events)
            if zModemRouter.isFilteringTail { scheduleZModemTailExpiry() }
            return
        }
        if let active = activeZModem {
            if zModemOutboundGate.peerDone {
                // 对端已发终止帧；本地引擎仍可能等待其后的 OO/尾帧才能收尾，继续完整喂给引擎；
                // 同时镜像缓存这些字节（shell 提示符/迟到尾包），会话结束后再回放到终端。
                pendingZModemPostPeerData.append(data)
                active.session.enqueueFromPeer(data)
                return
            }
            let scanned = zModemInboundScanner.consume(data)
            if scanned.newlyTerminated {
                // 必须在把终止帧交给引擎前闭合出站闸门：引擎收到后产生的应答/重复尾帧都会经过闸门。
                zModemOutboundGate.markPeerDone()
            }
            if !scanned.forward.isEmpty {
                active.session.enqueueFromPeer(scanned.forward)
            }
            if !scanned.after.isEmpty {
                pendingZModemPostPeerData.append(scanned.after)
            }
            return
        }
        handleZModemEvents(zModemRouter.consume(data))
    }

    private func handleZModemEvents(_ events: [ZModemStreamEvent]) {
        for event in events {
            switch event {
            case .terminal(let bytes):
                renderTerminal(bytes)
            case .begin(let direction, let bytes):
                beginZModem(direction: direction, data: bytes)
            case .transfer(let bytes):
                activeZModem?.session.enqueueFromPeer(bytes)
            }
        }
    }

    private func scheduleZModemTailExpiry() {
        zModemTailWorkItem?.cancel()
        zModemTailWorkItem = nil
        zModemTailGeneration &+= 1
        guard let deadline = zModemRouter.tailDeadline else { return }
        let now = zModemNow()
        let delay = max(0, deadline - now)
        let generation = zModemTailGeneration
        let item = DispatchWorkItem { [weak self] in
            self?.zModemTailTimerFired(generation: generation)
        }
        zModemTailWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func zModemTailTimerFired(generation: UInt64) {
        guard generation == zModemTailGeneration, zModemRouter.isFilteringTail else { return }
        expireZModemTail(at: zModemNow())
    }

    /// 驱动尾包过滤窗到期；返回是否仍处于过滤窗。测试可直接传入伪造时钟值。
    @discardableResult
    func expireZModemTail(at now: TimeInterval) -> Bool {
        let events = zModemRouter.expireTail(at: now)
        handleZModemEvents(events)
        if zModemRouter.isFilteringTail {
            scheduleZModemTailExpiry()
        } else {
            zModemTailWorkItem?.cancel()
            zModemTailWorkItem = nil
            zModemTailGeneration &+= 1
        }
        return zModemRouter.isFilteringTail
    }

    private func renderTerminal(_ data: Data) {
        // 输出可能滚屏，旧的行号锚点会指向错误内容，直接失效选区。
        clearSelection()
        let cleaned = zModemKnownOutputPending.consume(data)
        if !cleaned.isEmpty { screen.feed(cleaned) }
        needsDisplay = true
    }

    private func beginZModem(direction: ZModemDirection, data: Data) {
        cancelPendingTransportLoss()
        zModemTailWorkItem?.cancel()
        zModemTailWorkItem = nil
        zModemTailGeneration &+= 1
        nextZModemID &+= 1
        let id = nextZModemID
        zModemInboundScanner.reset()
        zModemOutboundGate = ZModemOutboundTailGate(direction: direction)
        pendingZModemPostPeerData.removeAll(keepingCapacity: false)
        // 发送方向的展示文件由授权记录提供（真实发送时已消费授权）；旧的静态注入仅用于测试。
        let sendFile = direction == .send ? zModemConfiguration.pendingSendFile() : nil
        let sendAuthorization = direction == .send ? zModemSendAuthorization?() : nil
        // 候选文件与目标在主线程快照；后台队列的回调只捕获这些局部常量，不再经 self 读取视图可变字段。
        let sendCandidate = direction == .send ? zModemSendCandidate?() : nil
        let displayFile = sendFile ?? sendAuthorization?.file ?? sendCandidate
        zModemSourceFile = displayFile
        let destination = sendAuthorization?.destination ?? zModemDestination()
        let sendAuthorizationProvider = zModemSendAuthorization
        var configuration = zModemConfiguration
        configuration.paneID = zModemPaneID
        configuration.destination = { destination }
        configuration.sendCandidate = { sendCandidate }
        configuration.sendAuthorization = {
            guard let current = sendAuthorizationProvider?(), current.file == displayFile else { return nil }
            return current
        }
        configuration.commitSendAuthorization = zModemCommitSendAuthorization
        configuration.restoreSendAuthorization = zModemRestoreSendAuthorization
        pendingZModemSendRequest = nil
        let session = ZModemAutoSession(
            direction: direction,
            configuration: configuration,
            onOutput: { [weak self] bytes in self?.forwardZModemOutput(bytes, id: id) },
            onCompletion: { [weak self] outcome in self?.finishZModem(outcome, id: id) },
            onProgress: { [weak self] progress in self?.updateZModemProgress(progress, id: id) }
        )
        activeZModem = ActiveZModem(id: id, direction: direction, session: session,
                                    fileName: displayFile?.lastPathComponent,
                                    expectedBytes: direction == .send ? Self.fileSize(displayFile) : nil,
                                    destination: destination)
        zModemLastReceivedFiles = []
        zModemLastCompletedFiles = []
        zModemBytesSent = 0
        zModemBytesReceived = 0
        let initial = Self.progressText(direction: direction, transferred: 0, expected: direction == .send ? Self.fileSize(displayFile) : nil,
                                        fileName: displayFile?.lastPathComponent)
        zModemProgressText = initial
        let status = direction == .receive ? "ZModem 正在接收…" : "ZModem 正在发送…"
        updateZModemStatus(status, summary: ZModemTransferSummary(direction: direction, fileName: displayFile?.lastPathComponent,
                                                                  transferredBytes: 0, expectedBytes: direction == .send ? Self.fileSize(displayFile) : nil,
                                                                  destination: destination, phase: .active))
        session.enqueueFromPeer(data)
        session.start()
    }

    private static func fileSize(_ url: URL?) -> Int? {
        guard let url else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    }

    private static func formatBytes(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
        }
        if bytes >= 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024)
        }
        return "\(bytes) 字节"
    }

    /// 只显示主传输方向的数据量：接收为本地已接收字节（文件名来自完成结果），发送为本地已发出字节与已知文件总大小。
    private static func progressText(direction: ZModemDirection, transferred: Int, expected: Int?, fileName: String?) -> String {
        let amount: String
        switch direction {
        case .receive:
            amount = "已接收 \(formatBytes(transferred))"
        case .send:
            if let expected, expected > 0 {
                let percent = min(100, Int((Double(transferred) / Double(expected)) * 100))
                amount = "已发送 \(percent)%（\(formatBytes(transferred)) / \(formatBytes(expected))）"
            } else {
                amount = "已发送 \(formatBytes(transferred))"
            }
        }
        if let fileName, !fileName.isEmpty { return "\(fileName) · \(amount)" }
        return amount
    }

    private func updateZModemProgress(_ progress: ZModemProgress, id: UInt64) {
        guard let active = activeZModem, active.id == id else { return }
        zModemBytesSent = progress.bytesSentToPeer
        zModemBytesReceived = progress.bytesReceivedFromPeer
        let transferred = active.direction == .receive ? progress.bytesReceivedFromPeer : progress.bytesSentToPeer
        let expected = active.direction == .send ? (progress.expectedBytes ?? active.expectedBytes) : nil
        let detail = Self.progressText(direction: active.direction, transferred: transferred, expected: expected,
                                       fileName: active.fileName)
        zModemProgressText = detail
        let verb = active.direction == .receive ? "接收" : "发送"
        updateZModemStatus("ZModem 正在\(verb)… \(detail)",
                           summary: ZModemTransferSummary(direction: active.direction, fileName: active.fileName,
                                                          transferredBytes: transferred, expectedBytes: expected,
                                                          destination: active.destination, phase: .active))
    }

    private func cancelPendingTransportLoss() {
        zModemTransportLossWorkItem?.cancel()
        zModemTransportLossWorkItem = nil
        zModemTransportLossGeneration &+= 1
    }

    /// readForPeer 产出的协议数据经出站闸门过滤后写回；对端结束后只放行一个必需的收尾帧，
    /// 避免本地 lrzsz 连发的重复 ZFIN/OO 在远端 shell 恢复 tty 后变成命令输入或污染历史。
    private func forwardZModemOutput(_ data: Data, id: UInt64) {
        guard activeZModem?.id == id else { return }
        let filtered = zModemOutboundGate.consume(data)
        guard !filtered.isEmpty else { return }
        onInput?(filtered)
    }

    /// 把对端终止帧之后缓存的内容（shell 提示符等）通过尾包路由回放；普通文本立即渲染，迟到协议尾包被过滤。
    private func replayPendingPostPeerOutput(at now: TimeInterval) {
        guard !pendingZModemPostPeerData.isEmpty else { return }
        let mirrored = pendingZModemPostPeerData
        pendingZModemPostPeerData.removeAll(keepingCapacity: false)
        // 协议尾控制（OO/重复 ZFIN/CAN/换行）在镜像里直接丢弃；只把提示符等普通内容交给尾包窗口。
        let cleaned = ZModemInboundTerminationScanner.trimmingLeadingProtocolTail(mirrored)
        guard !cleaned.isEmpty else { return }
        let prefix = zModemKnownOutputPending.flush()
        let data = ZModemKnownOutput.cleaning(prefix + cleaned)
        guard !data.isEmpty else { return }
        handleZModemEvents(zModemRouter.consume(data, at: now))
    }

    private func finishZModem(_ outcome: ZModemAutoOutcome, id: UInt64) {
        guard let active = activeZModem, active.id == id else { return }
        activeZModem = nil
        cancelPendingTransportLoss()
        let context: ZModemTailContext
        let completed: Bool
        if case .completed = outcome { completed = true } else { completed = false }
        switch active.direction {
        case .receive: context = completed ? .receiveCompleted : .receiveInterrupted
        case .send: context = completed ? .sendCompleted : .sendInterrupted
        }
        let now = zModemNow()
        zModemRouter.beginTailFilter(at: now, timing: zModemTailTiming, context: context)
        replayPendingPostPeerOutput(at: now)
        if zModemRouter.isFilteringTail { scheduleZModemTailExpiry() }
        let transferred = active.direction == .receive ? zModemBytesReceived : zModemBytesSent
        let expected = active.direction == .send ? active.expectedBytes : nil
        let status: String
        var phase: ZModemTransferPhase
        switch outcome {
        case .needsSendConfirmation(let file, let size):
            let request = ZModemSendRequest(paneID: paneID, file: file, fileSize: size,
                                            destination: active.destination)
            pendingZModemSendRequest = request
            zModemSummary = ZModemTransferSummary(direction: .send, fileName: file.lastPathComponent,
                                                  transferredBytes: 0, expectedBytes: size,
                                                  destination: active.destination, phase: .awaitingConfirmation)
            updateZModemStatus("ZModem 等待确认发送：\(file.lastPathComponent)")
            zModemConfirmationPresenter?(request)
            return
        case .completed(let files):
            if active.direction == .receive {
                zModemLastReceivedFiles = files
                zModemLastCompletedFiles = files
                let name = files.count == 1 ? files[0].lastPathComponent : nil
                status = files.count == 1
                    ? "ZModem 接收完成：\(files[0].lastPathComponent)"
                    : "ZModem 接收完成：\(files.count) 个文件"
                zModemProgressText = Self.progressText(direction: .receive, transferred: transferred, expected: nil, fileName: name)
                phase = .completed
            } else {
                zModemLastReceivedFiles = []
                zModemLastCompletedFiles = []
                status = active.fileName.map { "ZModem 发送完成：\($0)" } ?? "ZModem 发送完成"
                zModemProgressText = Self.progressText(direction: .send, transferred: transferred, expected: expected, fileName: active.fileName)
                phase = .completed
            }
        case .cancelled(let reason):
            status = reason.map { "ZModem 已取消：\($0)" } ?? "ZModem 传输已取消"
            phase = .cancelled
        case .failed(let reason):
            status = "ZModem 传输失败：\(reason)"
            phase = .failed
        }
        updateZModemStatus(status, summary: ZModemTransferSummary(direction: active.direction, fileName: active.fileName,
                                                                  transferredBytes: transferred, expectedBytes: expected,
                                                                  destination: active.destination, phase: phase))
    }

    private func updateZModemStatus(_ text: String, summary: ZModemTransferSummary? = nil) {
        zModemStatusText = text
        if let summary { zModemSummary = summary }
        needsDisplay = true
        onZModemStatus?(text)
        NotificationCenter.default.post(name: Self.zModemStatusDidChange, object: self, userInfo: ["status": text])
    }

    /// 用户同意该发送请求后转为一次性授权并重新触发远端 B01 的发送握手（仅限此窗格）。
    @discardableResult
    public func approvePendingZModemSend(lifetime: TimeInterval = 300) -> Bool {
        guard let request = pendingZModemSendRequest, activeZModem == nil else { return false }
        guard FileManager.default.fileExists(atPath: request.file.path) else {
            pendingZModemSendRequest = nil
            updateZModemStatus("ZModem 发送失败：文件已不存在")
            return false
        }
        pendingZModemSendRequest = nil
        zModemOnUserApproval?(request, lifetime)
        return true
    }

    /// 用户拒绝待确认请求：不启动引擎、不发送文件，向远端回写取消序列并恢复终端。
    public func rejectPendingZModemSend() {
        guard pendingZModemSendRequest != nil, activeZModem == nil else { return }
        pendingZModemSendRequest = nil
        onInput?(ZModemAutoSession.abortSequence)
        updateZModemStatus("ZModem 已取消：未授权发送文件")
    }

    public func clearZModemStatus() {
        guard activeZModem == nil, zModemStatusText != nil else { return }
        zModemStatusText = nil
        zModemProgressText = nil
        zModemSummary = nil
        needsDisplay = true
        NotificationCenter.default.post(name: Self.zModemStatusDidChange, object: self, userInfo: ["status": ""])
    }

    /// 取消当前自动传输并退出接管；后续远端字节进入尾包过滤窗，普通输出立即恢复终端渲染。
    public func cancelZModemTransfer() {
        guard let active = activeZModem else { return }
        activeZModem = nil
        cancelPendingTransportLoss()
        let context: ZModemTailContext = active.direction == .receive ? .receiveInterrupted : .sendInterrupted
        let now = zModemNow()
        zModemRouter.beginTailFilter(at: now, timing: zModemTailTiming, context: context)
        replayPendingPostPeerOutput(at: now)
        if zModemRouter.isFilteringTail { scheduleZModemTailExpiry() }
        // 对端已发 ZFIN 说明远端程序结束、tty 可能已回到 shell；此时再发 CAN 会污染输入，只需取消本地引擎。
        if let onInput, !zModemOutboundGate.peerDone { onInput(ZModemAutoSession.abortSequence) }
        active.session.cancel()
        zModemSummary = active.summary(phase: .cancelled, transferred: active.direction == .receive ? zModemBytesReceived : zModemBytesSent)
        updateZModemStatus("ZModem 传输已取消")
    }

    /// SSH 退出/断线或本地 PTY 消失时调用：先给排空期，若会话仍未自然结束则写 CAN 并取消本地引擎。
    /// 正常情况下尾包与本地引擎在 grace 内完成时不会被误取消。
    func handleZModemTransportLoss(reason: String, grace: TimeInterval? = nil) {
        guard let active = activeZModem else { return }
        cancelPendingTransportLoss()
        let delay = max(0, grace ?? zModemDisconnectGrace)
        let id = active.id
        let generation = zModemTransportLossGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.zModemTransportLossGeneration == generation,
                  let current = self.activeZModem, current.id == id else { return }
            self.zModemTransportLossWorkItem = nil
            self.abortActiveZModem(current, reason: reason)
        }
        zModemTransportLossWorkItem = work
        if delay <= 0 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func abortActiveZModem(_ active: ActiveZModem, reason: String?) {
        guard activeZModem?.id == active.id else { return }
        activeZModem = nil
        cancelPendingTransportLoss()
        let context: ZModemTailContext = active.direction == .receive ? .receiveInterrupted : .sendInterrupted
        let now = zModemNow()
        zModemRouter.beginTailFilter(at: now, timing: zModemTailTiming, context: context)
        replayPendingPostPeerOutput(at: now)
        if zModemRouter.isFilteringTail { scheduleZModemTailExpiry() }
        if let onInput, !zModemOutboundGate.peerDone { onInput(ZModemAutoSession.abortSequence) }
        active.session.cancel()
        zModemSummary = active.summary(phase: .cancelled, transferred: active.direction == .receive ? zModemBytesReceived : zModemBytesSent)
        if let reason {
            updateZModemStatus("ZModem 已取消：\(reason)")
        } else {
            updateZModemStatus("ZModem 传输已取消")
        }
    }

    private func abortZModemForTeardown() {
        guard let active = activeZModem else { return }
        activeZModem = nil
        cancelPendingTransportLoss()
        zModemTailWorkItem?.cancel()
        zModemTailWorkItem = nil
        zModemTailGeneration &+= 1
        zModemRouter.reset()
        pendingZModemPostPeerData.removeAll(keepingCapacity: false)
        zModemInboundScanner.reset()
        if let onInput, !zModemOutboundGate.peerDone { onInput(ZModemAutoSession.abortSequence) }
        active.session.cancel()
    }

    /// 接管期间把交互输入作为协议对端数据处理，不直接写入远端 shell。
    private func sendUserInput(_ data: Data) {
        if let active = activeZModem {
            active.session.enqueueFromPeer(data)
            return
        }
        onInput?(data)
    }

    public func applyTheme() {
        layer?.backgroundColor = MXTheme.palette.terminal.cgColor
        needsDisplay = true
    }

    public override func layout() {
        super.layout()
        let cols = max(20, Int(bounds.width / terminalCharWidth))
        let rows = max(5, Int(bounds.height / MXMetrics.terminalRowHeight))
        guard cols != lastCols || rows != lastRows else { return }
        clearSelection()
        lastCols = cols
        lastRows = rows
        screen.resize(cols: cols, rows: rows)
        layer?.backgroundColor = MXTheme.palette.terminal.cgColor
        onResize?(UInt16(cols), UInt16(rows))
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        let p = MXTheme.palette
        p.terminal.setFill()
        dirtyRect.fill()
        let font = MXTheme.terminalFont
        let charWidth = terminalCharWidth
        let rowHeight = MXMetrics.terminalRowHeight
        let selection = normalizedSelection
        if let selection {
            drawSelection(selection, dirtyRect: dirtyRect, charWidth: charWidth, rowHeight: rowHeight)
        }
        for row in 0..<min(screen.rows, screen.lines.count) {
            let cells = screen.lines[row]
            let y = CGFloat(row) * rowHeight
            if y + rowHeight < dirtyRect.minY || y > dirtyRect.maxY { continue }
            let selectedCols: ClosedRange<Int>?
            if let selection, row >= selection.startRow && row <= selection.endRow {
                let from = row == selection.startRow ? selection.startCol : 0
                let to = row == selection.endRow ? selection.endCol : screen.cols - 1
                selectedCols = from <= to ? from...to : nil
            } else {
                selectedCols = nil
            }
            var col = 0
            while col < min(screen.cols, cells.count) {
                let cell = cells[col]
                if cell.isWideContinuation {
                    col += 1
                    continue
                }
                let width = max(1, min(cell.displayWidth, 2))
                let x = CGFloat(col) * charWidth
                let cellPixelWidth = CGFloat(width) * charWidth
                if x + cellPixelWidth < dirtyRect.minX || x > dirtyRect.maxX {
                    col += width
                    continue
                }
                let (fg, bg) = resolvedColors(for: cell)
                let isSelected = selectedCols?.contains(col) ?? false
                if !isSelected && (cell.reverse || cell.bgColor != .default || cell.bg != 16) {
                    bg.setFill()
                    NSRect(x: x, y: y, width: cellPixelWidth + 0.5, height: rowHeight).fill()
                }
                if cell.ch != " " {
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: cell.bold ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : font,
                        .foregroundColor: fg
                    ]
                    (String(cell.ch) as NSString).draw(at: NSPoint(x: x, y: y + 1), withAttributes: attrs)
                    if cell.underline {
                        fg.setStroke()
                        let line = NSBezierPath()
                        line.move(to: NSPoint(x: x, y: y + rowHeight - 2))
                        line.line(to: NSPoint(x: x + cellPixelWidth, y: y + rowHeight - 2))
                        line.stroke()
                    }
                }
                col += width
            }
        }
        if screen.cursorVisible && screen.cursorY < screen.rows && screen.cursorX < screen.cols {
            let cursor = NSRect(x: CGFloat(screen.cursorX) * charWidth,
                                y: CGFloat(screen.cursorY) * rowHeight,
                                width: max(charWidth, 6), height: rowHeight)
            MXPalette.dark.brightText.withAlphaComponent(0.65).setFill()
            cursor.fill()
        }
    }

    private func drawSelection(_ selection: SelectionRange, dirtyRect: NSRect,
                               charWidth: CGFloat, rowHeight: CGFloat) {
        // 终端背景较深，用主题亮蓝半透明叠加才能在深浅主题下都看清选区。
        MXTheme.palette.selectionBorder.withAlphaComponent(0.4).setFill()
        for row in selection.startRow...selection.endRow {
            let y = CGFloat(row) * rowHeight
            if y + rowHeight < dirtyRect.minY || y > dirtyRect.maxY { continue }
            let from = row == selection.startRow ? selection.startCol : 0
            let to = row == selection.endRow ? selection.endCol : screen.cols - 1
            guard from <= to, row < screen.lines.count else { continue }
            let cells = screen.lines[row]
            var xStart: Int?
            var xEnd = 0
            var col = 0
            while col < min(screen.cols, cells.count) {
                let cell = cells[col]
                let width = cell.isWideContinuation ? 0 : max(1, min(cell.displayWidth, 2))
                if width > 0, col >= from, col <= to {
                    if xStart == nil { xStart = col }
                    xEnd = col + width
                }
                col += max(1, width)
            }
            guard let start = xStart else { continue }
            let x = CGFloat(start) * charWidth
            let width = CGFloat(xEnd - start) * charWidth
            if x + width < dirtyRect.minX || x > dirtyRect.maxX { continue }
            NSRect(x: x, y: y, width: width, height: rowHeight).fill()
        }
    }

    /// SGR 7 反显：渲染时交换前景/背景；Cell 保留原始颜色与 reverse 标志。
    func resolvedColors(for cell: TermScreen.Cell) -> (fg: NSColor, bg: NSColor) {
        let fg = color(for: cell.fgColor, fallbackIndex: cell.fg)
        let bg = cell.bgColor == .default && cell.bg == 16
            ? MXTheme.palette.terminal : color(for: cell.bgColor, fallbackIndex: cell.bg)
        return cell.reverse ? (fg: bg, bg: fg) : (fg: fg, bg: bg)
    }

    private func color(for value: TermColor, fallbackIndex: UInt8) -> NSColor {
        switch value {
        case .default:
            return fallbackIndex == 16 ? MXPalette.dark.brightText : palette(index: fallbackIndex)
        case .palette(let index):
            return palette(index: index)
        case .rgb(let r, let g, let b):
            return NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        }
    }

    private func palette(index: UInt8) -> NSColor {
        let base: [UInt32] = [0x000000, 0xcd3131, 0x0dbc79, 0xe5e510, 0x2472c8, 0xbc3fbc, 0x11a8cd, 0xe5e5e5,
                              0x666666, 0xf14c4c, 0x23d18b, 0xf5f543, 0x3b8eea, 0xd670d6, 0x29b8db, 0xffffff]
        if index < 16 { return NSColor(hex: base[Int(index)]) }
        if index < 232 {
            let v = Int(index) - 16
            let levels: [CGFloat] = [0, 95, 135, 175, 215, 255]
            return NSColor(srgbRed: levels[v / 36] / 255,
                           green: levels[(v / 6) % 6] / 255,
                           blue: levels[v % 6] / 255, alpha: 1)
        }
        let gray = CGFloat(8 + (Int(index) - 232) * 10) / 255
        return NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1)
    }

    func copySelection() {
        guard !selectedText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selectedText, forType: .string)
    }

    func pasteClipboard() {
        clearSelection()
        if let text = NSPasteboard.general.string(forType: .string) {
            sendUserInput(Data(text.utf8))
        }
    }

    public override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v":
                pasteClipboard()
                return
            case "c":
                copySelection()
                return
            default:
                // 未实现的 ⌘ 快捷键（⌘A、⌘F 等）直接消费；
                // 漏发裸字符到 PTY 等价于用户未按 ⌘ 时敲了该字符。
                return
            }
        }
        clearSelection()
        guard let chars = event.characters, !chars.isEmpty else { return }
        if let sequence = controlSequence(for: event) {
            sendUserInput(Data(sequence.utf8))
            return
        }
        sendUserInput(Data(chars.utf8))
    }

    private func controlSequence(for event: NSEvent) -> String? {
        switch event.keyCode {
        case 36: return "\r"
        case 48: return "\t"
        case 51: return "\u{7f}"
        case 53: return "\u{1b}"
        case 123: return "\u{1b}[D"
        case 124: return "\u{1b}[C"
        case 125: return "\u{1b}[B"
        case 126: return "\u{1b}[A"
        case 115: return "\u{1b}[H"
        case 119: return "\u{1b}[F"
        case 116: return "\u{1b}[5~"
        case 121: return "\u{1b}[6~"
        default: return nil
        }
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        clearSelection()
        let position = cellPosition(from: convert(event.locationInWindow, from: nil))
        if let encoded = screen.encodeMouseEventData(TermMouseEvent(kind: .press, button: .left, col: position.col, row: position.row)) {
            sendUserInput(encoded)
            return
        }
        guard event.buttonNumber == 0 else { return }
        selectionAnchor = position
        selectionHead = position
        updateSelectedText()
    }

    public override func mouseDragged(with event: NSEvent) {
        let position = cellPosition(from: convert(event.locationInWindow, from: nil))
        if let encoded = screen.encodeMouseEventData(TermMouseEvent(kind: .move, button: .left, col: position.col, row: position.row)) {
            sendUserInput(encoded)
            return
        }
        guard selectionAnchor != nil else { return }
        selectionHead = position
        updateSelectedText()
    }

    public override func mouseUp(with event: NSEvent) {
        let position = cellPosition(from: convert(event.locationInWindow, from: nil))
        if let encoded = screen.encodeMouseEventData(TermMouseEvent(kind: .release, button: .left, col: position.col, row: position.row)) {
            sendUserInput(encoded)
        }
    }

    private func cellPosition(from point: NSPoint) -> CellPosition {
        let col = max(0, min(screen.cols - 1, Int(point.x / terminalCharWidth)))
        let row = max(0, min(screen.rows - 1, Int(point.y / MXMetrics.terminalRowHeight)))
        return CellPosition(row: row, col: col)
    }

    private var normalizedSelection: SelectionRange? {
        guard let anchor = selectionAnchor, let head = selectionHead, screen.rows > 0, screen.cols > 0 else { return nil }
        let a = CellPosition(row: min(anchor.row, screen.rows - 1), col: min(anchor.col, screen.cols - 1))
        let h = CellPosition(row: min(head.row, screen.rows - 1), col: min(head.col, screen.cols - 1))
        if a.row == h.row {
            return SelectionRange(startRow: a.row, startCol: min(a.col, h.col),
                                  endRow: h.row, endCol: max(a.col, h.col))
        }
        if a.row < h.row {
            return SelectionRange(startRow: a.row, startCol: a.col, endRow: h.row, endCol: h.col)
        }
        return SelectionRange(startRow: h.row, startCol: h.col, endRow: a.row, endCol: a.col)
    }

    private func updateSelectedText() {
        guard let selection = normalizedSelection else {
            selectedText = ""
            return
        }
        var lines: [String] = []
        for row in selection.startRow...selection.endRow {
            guard row < screen.lines.count else { break }
            let cells = screen.lines[row]
            let from = row == selection.startRow ? selection.startCol : 0
            let to = min(row == selection.endRow ? selection.endCol : screen.cols - 1, cells.count - 1)
            guard from <= to, from < cells.count else { continue }
            lines.append(String(cells[from...to].compactMap { cell in
                cell.isWideContinuation ? nil : cell.ch
            }))
        }
        selectedText = lines.joined(separator: "\n")
    }

    private func clearSelection() {
        guard selectionAnchor != nil || selectionHead != nil else { return }
        selectionAnchor = nil
        selectionHead = nil
        selectedText = ""
        needsDisplay = true
    }

    public override func scrollWheel(with event: NSEvent) {
        if event.deltaY == 0 { return }
        // 滚轮事件坐标必须取指针位置；取光标位置会让开启鼠标跟踪的应用收到错误单元格。
        let position = cellPosition(from: convert(event.locationInWindow, from: nil))
        let encoded = screen.encodeMouseEventData(TermMouseEvent(
            kind: event.deltaY > 0 ? .wheelUp : .wheelDown, button: .none,
            col: position.col, row: position.row))
        if let encoded { sendUserInput(encoded) }
    }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                  green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}
