import AppKit
import UniformTypeIdentifiers

private final class MXFlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class MXRootView: NSView {
    let toolbar = MXFlippedView()
    let tabStrip = MXTabStripView()
    let sidebar = MXFlippedView()
    let content = MXFlippedView()
    let statusBar = MXStatusBarView()
    var onLayout: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = MXTheme.palette.main.cgColor
        for view in [toolbar, tabStrip, sidebar, content, statusBar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func layout() {
        super.layout()
        let width = bounds.width
        let height = bounds.height
        let chrome = MXMetrics.toolbarHeight + MXMetrics.tabStripHeight + MXMetrics.statusBarHeight
        toolbar.frame = NSRect(x: 0, y: 0, width: width, height: MXMetrics.toolbarHeight)
        tabStrip.frame = NSRect(x: 0, y: MXMetrics.toolbarHeight, width: width, height: MXMetrics.tabStripHeight)
        let bodyY = MXMetrics.toolbarHeight + MXMetrics.tabStripHeight
        let bodyH = max(0, height - chrome)
        sidebar.frame = NSRect(x: 0, y: bodyY, width: MXMetrics.sidebarWidth, height: bodyH)
        content.frame = NSRect(x: MXMetrics.sidebarWidth, y: bodyY,
                               width: max(0, width - MXMetrics.sidebarWidth), height: bodyH)
        statusBar.frame = NSRect(x: 0, y: height - MXMetrics.statusBarHeight,
                                 width: width, height: MXMetrics.statusBarHeight)
        onLayout?()
    }
}

@MainActor
public final class MXMainWindowController: NSWindowController, NSWindowDelegate {
    private let root = MXRootView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
    private let sidebarIconBar = MXFlippedView()
    private let sidebarDivider = NSView()
    private let sidebarScroll = NSScrollView()
    private let toolbarSeparator = NSView()
    private var toolbarLabels: [NSTextField] = []
    private var sidebarButtons: [NSButton] = []
    private let sessionTree = MXSessionTreeView()
    private let sftpPanel = MXSFTPPanelView()
    private let homeView = MXHomeView()
    private let splitView = MXTerminalSplitView()
    private let tabManager = TabManager()
    private let longTail = MXLongTailActions()
    private var store: SessionStore
    private var service: SessionService
    private let storeURL: URL
    private var showingHome = true
    private var themeMode: MXThemeMode = .dark
    private var remoteInput: [UUID: (Data) -> Void] = [:]
    private var remoteResize: [UUID: (UInt16, UInt16) -> Void] = [:]
    private var remoteConnections: [UUID: Any] = [:]
    private var rdpClients: [String: RDPClient] = [:]
    private var reconnectControllers: [UUID: MXSSHReconnectController] = [:]
    private var zModemWatchdog = ZModemTransportWatchdog()
    private var zModemLifecycleTimer: DispatchSourceTimer?
    private let zModemLifecycleInterval: TimeInterval = 0.05

    private func zModemView(for pane: UUID) -> MXTerminalView? {
        splitView.subviews.compactMap { $0 as? MXTerminalView }
            .first(where: { $0.paneID == pane })
    }

    private func cancelZModem(on pane: UUID) {
        zModemView(for: pane)?.cancelZModemTransfer()
    }

    /// SSH 退出/断线时给队列里的尾包与本地引擎一个短暂排空期；自然完成则不会被取消。
    private func handleZModemTransportLoss(on pane: UUID, reason: String) {
        zModemView(for: pane)?.handleZModemTransportLoss(reason: reason)
    }

    /// 按窗格注入 ZModem 发送配置：仅本窗格自己的候选/一次性授权生效，不跨标签、分屏或主机共享文件。
    private func configureZModemViews() {
        for case let view as MXTerminalView in splitView.subviews {
            let pane = view.paneID
            let destination = zModemDestination(for: pane)
            view.zModemPaneID = pane
            view.zModemDestination = { [weak self] in self?.zModemDestination(for: pane) ?? destination }
            view.zModemSendCandidate = { [weak self] in self?.zModemSendCandidates[pane] }
            view.zModemSendAuthorization = { [weak self] in
                self?.zModemSendStore.validAuthorization(for: pane, destination: self?.zModemDestination(for: pane) ?? destination)
            }
            view.zModemCommitSendAuthorization = { [weak self] authorization in
                self?.zModemSendStore.consumeAuthorization(authorization)
            }
            view.zModemRestoreSendAuthorization = { [weak self] authorization in
                self?.zModemSendStore.restoreAuthorization(authorization)
            }
            view.zModemOnUserApproval = { [weak self] request, lifetime in
                guard let self, self.zModemSendStore.approve(request, lifetime: lifetime) else { return }
                self.zModemSendCandidates[pane] = request.file
                // 重放真实 B01 引导头（**\x18B01）以开始发送；授权刚写入且为一次性，确认后不会再次要求确认。
                self.splitView.feed(paneID: pane, data: Data(ZModemStreamRouter.headerPrefix + [0x31]))
            }
            view.zModemConfirmationPresenter = { [weak self] request in
                self?.presentZModemSendConfirmation(request)
            }
        }
    }

    private var zModemSendStore: ZModemSendSourceStore { ZModemSendSourceStore.shared }
    /// 每个窗格最近一次明确选择/确认的文件（仅用于用户确认弹窗的候选；不构成发送授权）。
    private var zModemSendCandidates: [UUID: URL] = [:]

    private func zModemDestination(for pane: UUID) -> String {
        if let controller = reconnectControllers[pane] {
            return controller.destinationDisplay
        }
        if let key = tabManager.tabs.first(where: { $0.layout.paneIDs.contains(pane) })?.sessionPath?.key, !key.isEmpty {
            return key
        }
        return "本地终端"
    }

    /// 面板选择文件时仅授权当前活动窗格；候选同时记入该窗格，供之后的远端 rz 请求确认。
    private func presentZModemSendConfirmation(_ request: ZModemSendRequest) {
        guard zModemView(for: request.paneID)?.pendingZModemSendRequest == request else { return }
        let sizeText = request.fileSize.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "未知大小"
        let alert = NSAlert()
        alert.messageText = "确认发送文件？"
        alert.informativeText = "远端 \(request.destination) 请求接收文件：\n\(request.file.lastPathComponent)（\(sizeText)）\n路径：\(request.file.path)\n\n允许后仅此窗格可发送一次。"
        alert.addButton(withTitle: "允许一次")
        alert.addButton(withTitle: "拒绝")
        guard alert.runModal() == .alertFirstButtonReturn else {
            zModemView(for: request.paneID)?.rejectPendingZModemSend()
            return
        }
        zModemView(for: request.paneID)?.approvePendingZModemSend()
    }

    private func startZModemLifecycleMonitor() {
        guard zModemLifecycleTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + zModemLifecycleInterval,
                       repeating: zModemLifecycleInterval,
                       leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.checkZModemPaneLifecycle() }
        zModemLifecycleTimer = timer
        timer.resume()
    }

    private func stopZModemLifecycleMonitor() {
        zModemLifecycleTimer?.cancel()
        zModemLifecycleTimer = nil
        zModemWatchdog.reset()
    }

    private func zModemSnapshot(for pane: UUID) -> ZModemPaneSnapshot {
        guard tabManager.tabs.contains(where: { $0.layout.paneIDs.contains(pane) }) else {
            return ZModemPaneSnapshot(isOpen: false, isLocalProcess: false, processIdentifier: nil)
        }
        // SSH 面板由 reconnectControllers 管理，没有 PtySession；其余活动面板按本地 PTY 观察。
        let isLocal = reconnectControllers[pane] == nil
        return ZModemPaneSnapshot(isOpen: true, isLocalProcess: isLocal,
                                  processIdentifier: isLocal ? tabManager.processIdentifier(for: pane) : nil)
    }

    private func checkZModemPaneLifecycle() {
        let activeViews = splitView.subviews.compactMap { $0 as? MXTerminalView }
            .filter { $0.isZModemTransferActive }
        if activeViews.isEmpty {
            stopZModemLifecycleMonitor()
            return
        }
        let activePanes = Set(activeViews.map(\.paneID))
        for view in activeViews {
            let event = zModemWatchdog.observe(pane: view.paneID, snapshot: zModemSnapshot(for: view.paneID))
            switch event {
            case .paneClosed:
                view.handleZModemTransportLoss(reason: "终端已关闭", grace: 0)
            case .localProcessExited:
                view.handleZModemTransportLoss(reason: "终端进程已退出", grace: 0)
            case nil:
                break
            }
        }
        // 已不活动的 pane 不再保留 pid，避免后续同 id 复用误判。
        for pane in zModemWatchdog.knownPanes where !activePanes.contains(pane) {
            zModemWatchdog.forget(pane)
        }
    }

    private func cleanupPane(_ pane: UUID) {
        cancelZModem(on: pane)
        remoteInput.removeValue(forKey: pane)
        remoteResize.removeValue(forKey: pane)
        remoteConnections.removeValue(forKey: pane)
        reconnectControllers.removeValue(forKey: pane)?.stop()
        zModemSendStore.revoke(paneID: pane)
        zModemSendCandidates.removeValue(forKey: pane)
        zModemWatchdog.forget(pane)
        if let key = tabManager.tabs.first(where: { $0.layout.paneIDs.contains(pane) })?.sessionPath?.key {
            rdpClients.removeValue(forKey: key)?.stop()
        }
    }
    private var sidebarMode: SidebarMode = .sessions
    private var selectedSession: Session?
    private var terminalSize: String?
    private enum SidebarMode { case sessions, sftp }

    public init(storeURL: URL? = nil) {
        let url = storeURL ?? Self.defaultStoreURL()
        self.storeURL = url
        let loaded = (try? SessionStore.load(from: url).get())?.0 ?? SessionStore()
        self.store = loaded
        self.service = SessionService(store: loaded)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "MacXterm"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 800, height: 600)
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = root
        NotificationCenter.default.addObserver(self, selector: #selector(zModemStatusDidChange(_:)),
                                               name: MXTerminalView.zModemStatusDidChange, object: nil)
        root.onLayout = { [weak self] in self?.layoutInnerViews() }
        buildToolbar()
        buildSidebar()
        buildContent()
        bindActions()
        reloadSessions()
        showHome()
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
    deinit {
        zModemLifecycleTimer?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    public static func defaultStoreURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["MACXTERM_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override).appendingPathComponent("sessions.tsv")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".macxterm/sessions.tsv")
    }

    private func buildToolbar() {
        let toolbar = root.toolbar
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = MXTheme.palette.panel.cgColor
        let items: [(String, String, Selector)] = [
            ("star", "新建终端", #selector(newTerminalAction)),
            ("folder", "导入会话", #selector(importSessions)),
            ("keybox", "快速连接", #selector(quickConnect)),
            ("knife", "分屏", #selector(splitHorizontally)),
            ("plane", "导出会话", #selector(exportSessions)),
            ("userfolder", "切换主题", #selector(toggleTheme)),
            ("circle", "宏", #selector(showMacroAction)),
            ("hometab", "多重执行", #selector(showMultiExecAction)),
            ("plusbtn", "转发", #selector(showForwardingAction)),
            ("keybox-sm", "串口", #selector(showSerialAction)),
            ("folder", "关于", #selector(showAbout))
        ]
        toolbarLabels = []
        for (index, item) in items.enumerated() {
            let x = 29.5 + CGFloat(index) * MXMetrics.toolbarIconSpacing
            let button = NSButton(frame: NSRect(x: x - 14, y: MXMetrics.titlebarReserve + 4, width: 28, height: 24))
            button.bezelStyle = .inline
            button.isBordered = false
            button.image = scaledIcon(item.0, width: 22, height: 22)
            button.imagePosition = .imageOnly
            button.target = self
            button.action = item.2
            button.toolTip = item.1
            toolbar.addSubview(button)

            let label = NSTextField(labelWithString: item.1)
            label.font = MXTheme.font(size: 10)
            label.textColor = MXTheme.palette.toolbarLabel
            label.alignment = .center
            label.frame = NSRect(x: x - 28, y: MXMetrics.titlebarReserve + MXMetrics.toolbarIconRow + 4,
                                 width: 56, height: 18)
            toolbar.addSubview(label)
            toolbarLabels.append(label)
        }
        toolbarSeparator.wantsLayer = true
        toolbarSeparator.layer?.backgroundColor = MXTheme.palette.border.cgColor
        toolbar.addSubview(toolbarSeparator)
    }

    private func scaledIcon(_ name: String, width: CGFloat, height: CGFloat) -> NSImage? {
        guard let image = MXAssets.image(name) else { return nil }
        let copy = image.copy() as! NSImage
        copy.size = NSSize(width: width, height: height)
        return copy
    }

    private func buildSidebar() {
        let p = MXTheme.palette
        let sidebar = root.sidebar
        sidebar.wantsLayer = true
        sidebar.layer?.backgroundColor = p.panel.cgColor
        sidebarIconBar.frame = NSRect(x: 0, y: 0, width: MXMetrics.sidebarIconBar, height: sidebar.bounds.height)
        sidebarIconBar.wantsLayer = true
        sidebarIconBar.layer?.backgroundColor = p.panel.cgColor
        sidebarButtons = []
        for (index, item) in [("star", #selector(showSessions)), ("knife", #selector(showSFTP)),
                              ("plane", #selector(showSessions))].enumerated() {
            let button = NSButton(frame: NSRect(x: 2, y: 12 + CGFloat(index) * 44, width: 30, height: 30))
            button.bezelStyle = .inline
            button.isBordered = false
            button.image = scaledIcon(item.0, width: 28, height: 28)
            button.imagePosition = .imageOnly
            button.target = self
            button.action = item.1
            sidebarIconBar.addSubview(button)
            sidebarButtons.append(button)
        }
        sidebar.addSubview(sidebarIconBar)
        sidebarDivider.wantsLayer = true
        sidebarDivider.layer?.backgroundColor = p.border.cgColor
        sidebar.addSubview(sidebarDivider)

        sidebarScroll.drawsBackground = false
        sidebarScroll.hasVerticalScroller = true
        sidebarScroll.scrollerStyle = .overlay
        sidebarScroll.documentView = sessionTree
        sidebar.addSubview(sidebarScroll)
        sftpPanel.frame = NSRect(x: MXMetrics.sidebarIconBar + 1, y: 0,
                                 width: MXMetrics.sidebarWidth - MXMetrics.sidebarIconBar - 1,
                                 height: sidebar.bounds.height)
        sftpPanel.isHidden = true
        sftpPanel.onStatus = { [weak self] text in self?.root.statusBar.statusText = text }
        sidebar.addSubview(sftpPanel)
    }

    private func layoutInnerViews() {
        let sidebarH = root.sidebar.bounds.height
        sidebarIconBar.frame = NSRect(x: 0, y: 0, width: MXMetrics.sidebarIconBar, height: sidebarH)
        sidebarDivider.frame = NSRect(x: MXMetrics.sidebarIconBar, y: 0, width: 1, height: sidebarH)
        let treeWidth = MXMetrics.sidebarWidth - MXMetrics.sidebarIconBar - 1
        sidebarScroll.frame = NSRect(x: MXMetrics.sidebarIconBar + 1, y: 0, width: treeWidth, height: sidebarH)
        sessionTree.frame = NSRect(x: 0, y: 0, width: treeWidth, height: sidebarH)
        sftpPanel.frame = NSRect(x: MXMetrics.sidebarIconBar + 1, y: 0, width: treeWidth, height: sidebarH)
        toolbarSeparator.frame = NSRect(x: 0, y: MXMetrics.toolbarHeight - 1, width: root.toolbar.bounds.width, height: 1)
        homeView.frame = root.content.bounds
        splitView.frame = root.content.bounds
    }

    private func buildContent() {
        root.content.wantsLayer = true
        root.content.layer?.backgroundColor = MXTheme.palette.main.cgColor
        homeView.frame = root.content.bounds
        splitView.frame = root.content.bounds
        root.content.addSubview(homeView)
        root.content.addSubview(splitView)
        splitView.onInput = { [weak self] pane, data in
            guard let self else { return }
            if let handler = self.remoteInput[pane] { handler(data) }
            // 本地 PTY 直接写原始字节：键盘输入是 UTF-8，ZModem 回写则是任意二进制，经 String 解码会被替换字符破坏。
            else { self.tabManager.write(data: data, to: pane) }
        }
        splitView.onResize = { [weak self] pane, cols, rows in
            guard let self else { return }
            if let handler = self.remoteResize[pane] { handler(cols, rows) }
            else { self.tabManager.resize(pane, cols: cols, rows: rows) }
            self.terminalSize = "\(cols)×\(rows)"
            self.updateDetail()
        }
        tabManager.onOutput = { [weak self] pane, data in
            DispatchQueue.main.async { self?.splitView.feed(paneID: pane, data: data) }
        }
    }

    private func bindActions() {
        homeView.onNewTerminal = { [weak self] in _ = self?.newTerminal() }
        homeView.onQuickConnect = { [weak self] in self?.quickConnect() }
        homeView.onOpenSession = { [weak self] session in self?.openSession(session) }
        homeView.onSearch = { [weak self] text in self?.reloadSessions(filter: text) }
        root.tabStrip.onShowHome = { [weak self] in self?.showHome() }
        root.tabStrip.onNewTerminal = { [weak self] in _ = self?.newTerminal() }
        root.tabStrip.onQuickConnect = { [weak self] value in self?.connectQuick(value) }
        root.tabStrip.onSelectTab = { [weak self] id in self?.presentingTab(id) }
        root.tabStrip.onCloseTab = { [weak self] id in self?.closeTab(id) }
        sessionTree.onSelectSession = { [weak self] session in
            self?.selectedSession = session
            self?.root.statusBar.statusText = session.displayAddr
        }
        sessionTree.onActivateSession = { [weak self] session in self?.openSession(session) }
    }

    public func reloadSessions(filter: String = "") {
        service = SessionService(store: store)
        sessionTree.reload(sessions: store.sortedSessions(), filter: filter)
        homeView.reload(sessions: store.recent(limit: 9))
        updateDetail()
    }

    private func updateDetail() {
        let size = terminalSize.map { $0 + " · " } ?? ""
        root.statusBar.detailText = size + "\(store.sessions.count) 个会话 · \(themeMode == .dark ? "深色" : "浅色")"
    }

    public func showHome() {
        showingHome = true
        homeView.isHidden = false
        splitView.isHidden = true
        root.statusBar.statusText = "就绪"
        renderTabs()
    }

    private func renderTabs() {
        let items = tabManager.tabs.map {
            MXTabStripView.TabItem(id: $0.id, title: $0.sessionPath?.name ?? "终端", isHome: false)
        }
        root.tabStrip.render(tabs: items, activeID: showingHome ? nil : tabManager.activeTabID)
    }

    @discardableResult
    public func newTerminal() -> UUID? {
        guard let tab = tabManager.createTab() else {
            showAlert("无法启动本地终端")
            return nil
        }
        presentingTab(tab.id)
        return tab.id
    }

    private func presentingTab(_ id: UUID) {
        showingHome = false
        homeView.isHidden = true
        splitView.isHidden = false
        tabManager.selectTab(id)
        if let tab = tabManager.tabs.first(where: { $0.id == id }) {
            splitView.render(layout: tab.layout)
            configureZModemViews()
            splitView.focus(paneID: tab.activePaneID)
            root.statusBar.statusText = tab.sessionPath?.display ?? "本地终端"
        }
        renderTabs()
    }

    public func openSession(_ session: Session) {
        selectedSession = session
        service.store.touch(session.path.key)
        store = service.store
        try? store.save(to: storeURL)
        reloadSessions()
        switch session.kind {
        case .localShell, .wsl:
            if let tab = tabManager.createTab(sessionPath: session.path) { presentingTab(tab.id) }
        case .ssh:
            connectSSH(session)
        case .rdp:
            connectRDP(session)
        case .vnc:
            _ = longTail.showVNC(from: window, session: session, credentials: KeychainCredentialStore())
        case .serial:
            _ = longTail.showSerial(from: window)
        default:
            showAlert("\(session.kind.displayName) 会话界面接入中，请先用命令行工具连接")
        }
    }

    private func connectSSH(_ session: Session) {
        guard var config = try? service.sshConfig(forSession: session.path.key, credentials: KeychainCredentialStore()) else {
            showAlert("请先为该 SSH 会话保存密码或私钥，或启动 ssh-agent")
            return
        }
        if config.authMethod == .custom {
            guard let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !socket.isEmpty else {
                showAlert("该会话未保存密码或私钥，且未检测到 ssh-agent（SSH_AUTH_SOCK）")
                return
            }
            config.authMethod = .sshAgent
        }
        guard let tab = tabManager.createTab(sessionPath: session.path) else { return }
        let pane = tab.activePaneID
        let controller = MXSSHReconnectController(
            config: config,
            onOutput: { [weak self] data in
                DispatchQueue.main.async { self?.splitView.feed(paneID: pane, data: data) }
            },
            onExit: { [weak self] _ in
                guard let self else { return }
                self.handleZModemTransportLoss(on: pane, reason: "SSH 会话已退出")
                self.zModemSendStore.revoke(paneID: pane)
                self.zModemSendCandidates.removeValue(forKey: pane)
            },
            onStateChange: { [weak self] state in
                DispatchQueue.main.async {
                    guard let self, self.reconnectControllers[pane] != nil else { return }
                    if state != .connected {
                        self.handleZModemTransportLoss(on: pane, reason: "SSH 连接已断开")
                        self.zModemSendStore.revoke(paneID: pane)
                        self.zModemSendCandidates.removeValue(forKey: pane)
                    }
                    let optInHint = SystemSSHSupport.requiresSystemSSH(config.authMethod)
                        ? nil : SSHConfigOptInStatus.detectForPureSwift().statusBarHint
                    let suffix = optInHint.map { " · \($0)" } ?? ""
                    self.root.statusBar.statusText = "\(session.displayAddr) · \(self.describe(state))\(suffix)"
                }
            }
        )
        controller.onAgentSigningState = { [weak self] agentState in
            guard let self, self.reconnectControllers[pane] === controller else { return }
            switch agentState {
            case .waiting:
                self.root.statusBar.statusText = "\(session.displayAddr) · \(agentState.displayText)"
                self.root.statusBar.actionTitle = "取消等待"
                self.root.statusBar.onAction = { [weak self] in
                    self?.reconnectControllers[pane]?.cancelAgentSigning()
                }
            case .succeeded, .cancelled:
                self.root.statusBar.statusText = "\(session.displayAddr) · \(agentState.displayText)"
                self.root.statusBar.actionTitle = nil
                self.root.statusBar.onAction = nil
            case .failed(let reason):
                self.root.statusBar.statusText = "\(session.displayAddr) · ssh-agent 签名失败：\(reason)"
                self.root.statusBar.actionTitle = nil
                self.root.statusBar.onAction = nil
            }
        }
        reconnectControllers[pane] = controller
        if SystemSSHSupport.requiresSystemSSH(config.authMethod) {
            root.statusBar.statusText = "\(session.displayAddr) · 加密私钥使用系统 ssh 认证（临时 known_hosts 严格校验）"
        } else if let hint = SSHConfigOptInStatus.detectForPureSwift().statusBarHint {
            root.statusBar.statusText = "\(session.displayAddr) · \(hint)"
        }
        remoteInput[pane] = { controller.write($0) }
        remoteResize[pane] = { controller.resize(cols: $0, rows: $1) }
        presentingTab(tab.id)
        controller.start()
    }

    private func connectRDP(_ session: Session) {
        Task { @MainActor in
            do {
                let client = try await service.startRDP(for: session.path, credentials: KeychainCredentialStore(),
                                                        certificatePrompt: RDPCertificateAlert.prompt)
                root.statusBar.statusText = "RDP 已启动：\(session.displayAddr)"
                rdpClients[session.path.key] = client
            } catch RDPError.certificateRejected {
                root.statusBar.statusText = "已取消 RDP 连接"
            } catch {
                showAlert("RDP 连接失败：\(error.localizedDescription)")
            }
        }
    }

    private func connectQuick(_ value: String) {
        let parts = value.split(separator: "@")
        let hostUser = parts.count == 2 ? String(parts[0]) : nil
        let host = parts.count == 2 ? String(parts[1]) : value
        guard !host.isEmpty else { return }
        let name = "Quick-" + host
        let session = Session(path: SessionPath([name]), name: name, kind: .ssh,
                              conn: ConnectionParams(host: host, port: 22, user: hostUser))
        store.add(session)
        reloadSessions()
        openSession(session)
    }

    private func showAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

extension MXMainWindowController {
    @objc func newTerminalAction() { _ = newTerminal() }
    @objc func showHomeAction() { showHome() }
    public func closeTab(_ id: UUID) {
        guard let tab = tabManager.tabs.first(where: { $0.id == id }) else { return }
        let wasActive = tabManager.activeTabID == id
        for pane in tab.layout.paneIDs { cleanupPane(pane) }
        tabManager.closeTab(id)
        if tabManager.tabs.isEmpty { showHome() }
        else if wasActive { presentingTab(tabManager.activeTabID!) }
        else { renderTabs() }
    }
    @objc func closeCurrentTabAction() {
        guard !showingHome, let id = tabManager.activeTabID else { return }
        closeTab(id)
    }
    @objc func importSessions() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ini") ?? .plainText, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let count = try service.importINI(path: url)
            store = service.store
            try store.save(to: storeURL)
            reloadSessions()
            root.statusBar.statusText = "已导入 \(count) 个会话"
        } catch { showAlert("导入失败：\(error.localizedDescription)") }
    }
    @objc func exportSessions() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "sessions.ini"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let result = try service.exportINI()
            try result.data.write(to: url)
            root.statusBar.statusText = "已导出 \(result.count) 个会话"
        } catch { showAlert("导出失败：\(error.localizedDescription)") }
    }
    @objc func quickConnect() { root.tabStrip.focusQuickField() }
    @objc func splitHorizontally() { splitPane(axis: .horizontal) }
    public func splitPane(axis: SplitAxis) {
        guard !showingHome, let tab = tabManager.activeTab else { return }
        guard let pane = tabManager.split(tab.activePaneID, axis: axis) else { return }
        splitView.render(layout: tab.layout)
        // 新分屏窗格同样要继承 ZModem 面板最近选定的发送文件，而不是等切换标签时才注入。
        configureZModemViews()
        splitView.focus(paneID: pane)
    }
    @objc func splitVertically() { splitPane(axis: .vertical) }
    @objc func copyText() { root.statusBar.statusText = "请选中终端文本后按 ⌘C 复制" }
    @objc func pasteText() {
        guard let text = NSPasteboard.general.string(forType: .string), let tab = tabManager.activeTab else { return }
        tabManager.write(text, to: tab.activePaneID)
    }
    @objc func toggleMacro() { showMacroAction() }
    @objc func showMacroAction() {
        _ = longTail.showMacro(from: window, manager: tabManager,
                               paneID: tabManager.activeTab?.activePaneID) { [weak self] text in
            guard let self, let pane = self.tabManager.activeTab?.activePaneID else { return false }
            return self.tabManager.write(text, to: pane)
        }
    }
    @objc func showMultiExecAction() {
        let targets = tabManager.tabs.map(\.activePaneID)
        _ = longTail.showMultiExec(from: window, targets: targets) { [weak self] text, pane in
            self?.tabManager.write(text, to: pane) ?? false
        }
    }
    @objc func showForwardingAction() { _ = longTail.showForwarding(from: window) }
    @objc func showSerialAction() { _ = longTail.showSerial(from: window) }
    @objc func showZModemAction() {
        let pane = showingHome ? nil : tabManager.activeTab?.activePaneID
        let controller = longTail.showZModem(from: window, targetPaneID: pane,
                                             targetDestination: pane.map { zModemDestination(for: $0) } ?? "本地终端")
        controller.onSendFileSelected = { [weak self] pane, file in
            self?.zModemSendCandidates[pane] = file
        }
    }
    @objc private func zModemStatusDidChange(_ notification: Notification) {
        guard let view = notification.object as? MXTerminalView,
              splitView.subviews.contains(where: { $0 === view }),
              let text = view.zModemStatusText else { return }
        root.statusBar.statusText = text
        if let summary = view.zModemSummary, summary.phase == .completed {
            let files = view.zModemLastCompletedFiles
            let actionTitle: String?
            switch summary.direction {
            case .receive: actionTitle = files.isEmpty ? nil : "在 Finder 中显示"
            case .send: actionTitle = summary.fileName == nil ? nil : "显示发送文件"
            }
            root.statusBar.actionTitle = actionTitle
            root.statusBar.onAction = { [weak self] in self?.revealZModemFiles(view) }
            recordZModemTransfer(view, summary: summary)
        } else if let summary = view.zModemSummary, summary.phase == .cancelled || summary.phase == .failed {
            let canRetry = summary.direction == .send
                && (zModemSendCandidates[view.paneID].map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
            root.statusBar.actionTitle = canRetry ? "重试发送" : nil
            root.statusBar.onAction = canRetry ? { [weak self] in self?.retryZModemSend(on: view) } : nil
            recordZModemTransfer(view, summary: summary)
        } else {
            root.statusBar.actionTitle = nil
            root.statusBar.onAction = nil
        }
        if view.isZModemTransferActive {
            startZModemLifecycleMonitor()
        } else if !splitView.subviews.contains(where: { ($0 as? MXTerminalView)?.isZModemTransferActive == true }) {
            stopZModemLifecycleMonitor()
        }
    }

    private func recordZModemTransfer(_ view: MXTerminalView, summary: ZModemTransferSummary) {
        let direction: MXTransferRecord.Direction = summary.direction == .receive ? .zmodemReceive : .zmodemSend
        let phase: MXTransferRecord.Phase
        switch summary.phase {
        case .completed: phase = .completed
        case .cancelled: phase = .cancelled
        case .failed: phase = .failed
        case .active, .awaitingConfirmation: return
        }
        let sourceFile = summary.direction == .send ? zModemSendCandidates[view.paneID] : nil
        let files = summary.direction == .receive ? view.zModemLastCompletedFiles
                    : (phase == .completed ? view.zModemLastCompletedFiles : (sourceFile.map { [$0] } ?? []))
        MXTransferHistory.shared.add(MXTransferRecord(
            direction: direction, phase: phase, fileName: summary.fileName,
            destination: summary.destination, transferredBytes: summary.transferredBytes,
            expectedBytes: summary.expectedBytes, files: files,
            detail: view.zModemStatusText ?? "", paneID: view.paneID))
    }

    private func retryZModemSend(on view: MXTerminalView) {
        guard splitView.subviews.contains(where: { $0 === view }),
              let file = zModemSendCandidates[view.paneID],
              FileManager.default.fileExists(atPath: file.path) else { return }
        let pane = view.paneID
        zModemSendStore.authorize(paneID: pane, file: file, destination: zModemDestination(for: pane))
        splitView.feed(paneID: pane, data: Data(ZModemStreamRouter.headerPrefix + [0x31]))
    }

    @objc func revealRecentTransfer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let record = MXTransferHistory.shared.record(id: id) else { return }
        if record.canReveal { NSWorkspace.shared.activateFileViewerSelecting(record.files) }
    }

    @objc func retryRecentTransfer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let record = MXTransferHistory.shared.record(id: id),
              record.direction == .zmodemSend, let paneID = record.paneID,
              let current = splitView.subviews.compactMap({ $0 as? MXTerminalView }).first(where: { $0.paneID == paneID }),
              zModemDestination(for: paneID) == record.destination,
              let file = zModemSendCandidates[paneID],
              FileManager.default.fileExists(atPath: file.path) else { return }
        retryZModemSend(on: current)
    }

    /// 完成后的状态栏入口：只定位文件，不自动打开或执行文件。
    private func revealZModemFiles(_ view: MXTerminalView) {
        let files = view.zModemLastCompletedFiles
        if !files.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(files)
            return
        }
        if let candidate = zModemSendCandidates[view.paneID], FileManager.default.fileExists(atPath: candidate.path) {
            NSWorkspace.shared.activateFileViewerSelecting([candidate])
        }
    }
    @objc func toggleTheme() {
        themeMode = themeMode == .dark ? .light : .dark
        MXTheme.mode = themeMode
        applyTheme()
        reloadSessions()
    }
    @objc func showSessions() {
        sidebarMode = .sessions
        sidebarScroll.isHidden = false
        sftpPanel.isHidden = true
    }
    @objc func showSFTP() {
        if let session = selectedSession {
            sftpPanel.prefill(host: session.conn.host, port: session.conn.port,
                              user: session.conn.user, sessionKey: session.path.key)
        }
        sidebarMode = .sftp
        sidebarScroll.isHidden = true
        sftpPanel.isHidden = false
    }

    @objc func retrySSHAction() {
        guard let pane = tabManager.activeTab?.activePaneID,
              let controller = reconnectControllers[pane] else { return }
        controller.retryNow()
    }

    @objc func stopSSHAction() {
        guard let pane = tabManager.activeTab?.activePaneID,
              let controller = reconnectControllers[pane] else { return }
        controller.stop()
        root.statusBar.statusText = "已停止自动重连"
    }

    private func describe(_ state: ConnectionState) -> String {
        switch state {
        case .disconnected: return "已断开"
        case .connecting(let attempt): return "连接中（第 \(attempt) 次）"
        case .connected: return "已连接"
        case .reconnecting(let failed, let delay): return "重连中（失败 \(failed) 次，\(Int(delay)) 秒后）"
        case .failed(let attempts): return "连接失败（\(attempts) 次）"
        }
    }
    @objc func showAbout() {
        let alert = NSAlert()
        alert.messageText = "MacXterm"
        alert.informativeText = "macOS 原生终端与远程桌面客户端"
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
    private func applyTheme() {
        root.layer?.backgroundColor = MXTheme.palette.main.cgColor
        root.toolbar.layer?.backgroundColor = MXTheme.palette.panel.cgColor
        root.sidebar.layer?.backgroundColor = MXTheme.palette.panel.cgColor
        root.content.layer?.backgroundColor = MXTheme.palette.main.cgColor
        sidebarIconBar.layer?.backgroundColor = MXTheme.palette.panel.cgColor
        sidebarDivider.layer?.backgroundColor = MXTheme.palette.border.cgColor
        toolbarSeparator.layer?.backgroundColor = MXTheme.palette.border.cgColor
        for label in toolbarLabels { label.textColor = MXTheme.palette.toolbarLabel }
        for button in sidebarButtons { button.contentTintColor = MXTheme.palette.treeText }
        homeView.applyTheme()
        splitView.applyTheme()
        root.tabStrip.applyTheme()
        root.statusBar.applyTheme()
        sftpPanel.applyTheme()
        sessionTree.needsDisplay = true
    }
}
