import AppKit

public final class MXSFTPPanelView: NSView {
    public enum Mode: String {
        case local, remote
    }

    public var onStatus: ((String) -> Void)?
    public var credentialStore: CredentialStore = KeychainCredentialStore()
    public var sessionKey: String?
    public var credentialProvider: ((String) -> String?)?
    public var connectTimeout: TimeInterval = 30
    public var idleTimeout: TimeInterval = 60
    public var retryCount: Int = 1
    /// 非空时使用私钥认证；口令按 sessionKey 从钥匙串即时读取，不写入控件。
    public var privateKeyPath: String? {
        get {
            let value = keyPathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        set { keyPathField.stringValue = newValue ?? "" }
    }
    public private(set) var mode: Mode = .local
    public var isRemoteConnected: Bool { remoteClient?.isConnected ?? false }

    private let localClient = LocalSftpClient()
    var makeRemoteClient: (SftpConfig) -> RemoteSftpClient = RemoteSftpClient.init(config:)
    private var remoteClient: RemoteSftpClient?
    private var activeRemoteClient: RemoteSftpClient?
    private var activeTask: Task<Void, any Error>?
    private var entries: [SftpEntry] = []
    private var localPath = NSHomeDirectory()
    private var remotePath = "."
    private var sessionGeneration: UInt64 = 0
    private var busy = false
    /// 列目录进行中也占用互斥，避免与上传/下载并发或乱序回写。
    private var listing = false

    private let modeControl = NSSegmentedControl()
    private let hostField = NSTextField()
    private let portField = NSTextField()
    private let userField = NSTextField()
    private let keyPathField = NSTextField()
    private let agentCheck = NSButton(checkboxWithTitle: "使用 ssh-agent", target: nil, action: nil)
    private let pathField = NSTextField()
    private let statusLabel = NSTextField(labelWithString: "")
    private let progressIndicator = NSProgressIndicator()
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()

    private lazy var connectButton = makeButton("连接", action: #selector(connectClicked))
    private lazy var cancelButton = makeButton("取消", action: #selector(cancelClicked))
    private lazy var uploadButton = makeButton("上传", action: #selector(uploadClicked))
    private lazy var downloadButton = makeButton("下载", action: #selector(downloadClicked))
    private lazy var mkdirButton = makeButton("新建目录", action: #selector(mkdirClicked))
    private lazy var renameButton = makeButton("重命名", action: #selector(renameClicked))
    private lazy var deleteButton = makeButton("删除", action: #selector(deleteClicked))
    private lazy var refreshButton = makeButton("刷新", action: #selector(refreshClicked))

    private var allButtons: [NSButton] {
        [connectButton, cancelButton, uploadButton, downloadButton,
         mkdirButton, renameButton, deleteButton, refreshButton]
    }

    private var activeClient: SftpClientProtocol? {
        mode == .local ? localClient : remoteClient
    }

    private var currentPath: String {
        mode == .local ? localPath : remotePath
    }

    public override var isFlipped: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
        Task { @MainActor in await reload(localPath) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func setup() {
        let p = MXTheme.palette
        wantsLayer = true
        layer?.backgroundColor = p.panel.cgColor

        modeControl.segmentCount = 2
        modeControl.setLabel("本地", forSegment: 0)
        modeControl.setLabel("远程", forSegment: 1)
        modeControl.selectedSegment = 0
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        addSubview(modeControl)

        // 列表必须先于按钮加入，保证滚动视图位于按钮下层，不会盖住最后一行动作按钮。
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.width = 230
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 20
        tableView.backgroundColor = p.panel
        tableView.gridColor = p.line
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(openEntry)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = tableView
        addSubview(scrollView)

        configureField(hostField, placeholder: "主机 10.0.0.1")
        configureField(portField, placeholder: "22")
        configureField(userField, placeholder: "用户 user")
        configureField(keyPathField, placeholder: "私钥路径 ~/.ssh/id_ed25519")
        portField.stringValue = "22"
        addSubview(hostField)
        addSubview(portField)
        addSubview(userField)
        addSubview(keyPathField)
        agentCheck.font = MXTheme.font(size: 11)
        agentCheck.toolTip = "通过 SSH_AUTH_SOCK 上的 ssh-agent 认证；未填写私钥路径时生效"
        addSubview(agentCheck)
        addSubview(connectButton)
        addSubview(cancelButton)

        pathField.font = MXTheme.font(size: 11)
        pathField.isBezeled = false
        pathField.drawsBackground = false
        pathField.focusRingType = .none
        pathField.textColor = p.mainText
        pathField.target = self
        pathField.action = #selector(pathEntered)
        addSubview(pathField)

        for button in [uploadButton, downloadButton, mkdirButton, renameButton, deleteButton, refreshButton] {
            addSubview(button)
        }

        progressIndicator.style = .bar
        progressIndicator.isIndeterminate = false
        progressIndicator.minValue = 0
        progressIndicator.maxValue = 1
        progressIndicator.doubleValue = 0
        progressIndicator.isHidden = true
        addSubview(progressIndicator)

        statusLabel.font = MXTheme.font(size: 10)
        statusLabel.textColor = p.secondary
        statusLabel.lineBreakMode = .byTruncatingTail
        addSubview(statusLabel)

        applyTheme()
        updateControls()
    }

    private static let buttonHeight: CGFloat = 24

    private func makeButton(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.wantsLayer = true
        button.layer?.cornerRadius = 3
        button.layer?.borderWidth = 1
        style(button)
        return button
    }

    private func style(_ button: NSButton) {
        button.attributedTitle = NSAttributedString(string: button.title, attributes: [
            .font: MXTheme.font(size: 11), .foregroundColor: MXTheme.palette.titleText
        ])
    }

    private func configureField(_ field: NSTextField, placeholder: String) {
        let p = MXTheme.palette
        field.placeholderString = placeholder
        field.font = MXTheme.font(size: 11)
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = p.main
        field.focusRingType = .none
        field.textColor = p.mainText
        field.wantsLayer = true
        field.layer?.cornerRadius = 3
        field.layer?.borderWidth = 1
        field.layer?.borderColor = p.border.cgColor
    }

    public func applyTheme() {
        let p = MXTheme.palette
        layer?.backgroundColor = p.panel.cgColor
        pathField.textColor = p.mainText
        for field in [hostField, portField, userField, keyPathField] {
            field.textColor = p.mainText
            field.backgroundColor = p.main
            field.layer?.borderColor = p.border.cgColor
        }
        statusLabel.textColor = p.secondary
        agentCheck.attributedTitle = NSAttributedString(string: "使用 ssh-agent", attributes: [
            .font: MXTheme.font(size: 11), .foregroundColor: p.treeText
        ])
        for button in allButtons {
            style(button)
            button.layer?.backgroundColor = p.buttonFill.cgColor
            button.layer?.borderColor = p.buttonBorder.cgColor
        }
        progressIndicator.controlTint = MXTheme.mode == .dark ? .blueControlTint : .graphiteControlTint
        tableView.backgroundColor = p.panel
        tableView.gridColor = p.line
        tableView.reloadData()
    }

    public override func layout() {
        super.layout()
        let width = bounds.width
        let innerWidth = width - 8
        var y: CGFloat = 4

        func place(_ view: NSView, height: CGFloat, x: CGFloat = 4, w: CGFloat? = nil) {
            guard !view.isHidden else { return }
            view.frame = NSRect(x: x, y: y, width: w ?? innerWidth, height: height)
            y += height + 4
        }

        place(modeControl, height: 22)
        place(hostField, height: 20)
        let halfGap: CGFloat = 4
        let halfWidth = (innerWidth - halfGap) / 2
        if !portField.isHidden || !userField.isHidden {
            let rowY = y
            if !portField.isHidden {
                portField.frame = NSRect(x: 4, y: rowY, width: min(56, halfWidth), height: 20)
            }
            if !userField.isHidden {
                let x = 4 + min(56, halfWidth) + halfGap
                userField.frame = NSRect(x: x, y: rowY, width: max(40, width - 4 - x), height: 20)
            }
            y = rowY + 24
        }
        place(keyPathField, height: 20)
        place(agentCheck, height: 20)
        // 取消与连接固定同一行，显隐不会推动下方动作按钮整行位移。
        if !connectButton.isHidden || !cancelButton.isHidden {
            let rowY = y
            if !connectButton.isHidden {
                connectButton.frame = NSRect(x: 4, y: rowY, width: halfWidth, height: Self.buttonHeight)
            }
            if !cancelButton.isHidden {
                cancelButton.frame = NSRect(x: 4 + halfWidth + halfGap, y: rowY,
                                            width: halfWidth, height: Self.buttonHeight)
            }
            y = rowY + Self.buttonHeight + 4
        }
        place(pathField, height: 20)

        // 圆角按钮的固有高度是 24，低于它 AppKit 会把标题与 bezel 压扁。
        let visibleActions = [uploadButton, downloadButton,
                              mkdirButton, renameButton, deleteButton, refreshButton]
            .filter { !$0.isHidden }
        var index = 0
        while index < visibleActions.count {
            let rowY = y
            let first = visibleActions[index]
            first.frame = NSRect(x: 4, y: rowY, width: halfWidth, height: Self.buttonHeight)
            if index + 1 < visibleActions.count {
                let second = visibleActions[index + 1]
                second.frame = NSRect(x: 4 + halfWidth + halfGap, y: rowY, width: halfWidth, height: Self.buttonHeight)
            }
            y = rowY + Self.buttonHeight + 4
            index += 2
        }

        let bottomInset: CGFloat = 22
        let tableHeight = max(0, bounds.height - y - bottomInset)
        scrollView.frame = NSRect(x: 0, y: y, width: width, height: tableHeight)
        tableView.frame = NSRect(x: 0, y: 0, width: width, height: tableHeight)
        progressIndicator.frame = NSRect(x: 4, y: bounds.height - 21, width: innerWidth, height: 5)
        statusLabel.frame = NSRect(x: 4, y: bounds.height - 16, width: innerWidth, height: 14)
    }

    private func updateControls() {
        let isRemote = mode == .remote
        let connected = isRemoteConnected
        let editable = remoteClient == nil && activeRemoteClient == nil
        modeControl.selectedSegment = isRemote ? 1 : 0
        for view in [hostField, portField, userField, keyPathField, agentCheck, connectButton] {
            view.isHidden = !isRemote
        }
        agentCheck.isEnabled = editable
        connectButton.isEnabled = editable || remoteClient != nil
        connectButton.title = connected ? "断开" : "连接"
        style(connectButton)
        hostField.isEnabled = editable
        portField.isEnabled = editable
        userField.isEnabled = editable
        keyPathField.isEnabled = editable
        cancelButton.isHidden = !busy
        downloadButton.isHidden = !isRemote
        mkdirButton.isHidden = !isRemote
        uploadButton.isHidden = !isRemote
        uploadButton.isEnabled = connected
        needsLayout = true
    }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
        onStatus?(text)
    }

    private func startProgress(indeterminate: Bool) {
        progressIndicator.isHidden = false
        progressIndicator.isIndeterminate = indeterminate
        progressIndicator.doubleValue = 0
    }

    private func updateProgress(_ done: Int64, _ total: Int64) {
        progressIndicator.isIndeterminate = false
        progressIndicator.maxValue = Double(max(total, 1))
        progressIndicator.doubleValue = Double(done)
    }

    private func finishProgress() {
        progressIndicator.isHidden = true
        progressIndicator.isIndeterminate = false
        progressIndicator.doubleValue = 0
    }

    private func finishBusy() {
        busy = false
        activeTask = nil
        activeRemoteClient = nil
        cancelButton.isHidden = true
        finishProgress()
        needsLayout = true
    }

    private func cleanupRemote() {
        // 代际号用于丢弃断开或切换前已发出的任务结果。
        activeRemoteClient?.cancel()
        activeTask?.cancel()
        sessionGeneration &+= 1
        let old = remoteClient
        remoteClient = nil
        remotePath = "."
        finishBusy()
        // SSHConnection.close() 会同步等待 NIO closeFuture，不能在主线程断开。
        if let old { Task.detached { old.disconnect() } }
        if mode == .remote {
            entries = []
            tableView.reloadData()
            pathField.stringValue = remotePath
        }
    }

    public func setMode(_ newMode: Mode) {
        guard newMode != mode else { return }
        if newMode == .local {
            cleanupRemote()
            mode = .local
            updateControls()
            setStatus("SFTP 本地")
            Task { await reload(localPath) }
        } else {
            mode = .remote
            updateControls()
            entries = []
            tableView.reloadData()
            pathField.stringValue = remotePath
            setStatus(remoteClient == nil ? "请输入连接信息（如 10.0.0.1 / user）" : "SFTP 远程：\(remotePath)")
            if remoteClient != nil { Task { await reload(remotePath) } }
        }
    }

    public func disconnectRemote() {
        cleanupRemote()
        updateControls()
        setStatus("已断开远程 SFTP")
    }

    public func prefill(host: String, port: UInt16, user: String?, sessionKey: String) {
        guard remoteClient == nil, activeRemoteClient == nil else { return }
        hostField.stringValue = host
        portField.stringValue = String(port == 0 ? 22 : port)
        userField.stringValue = user ?? ""
        self.sessionKey = sessionKey
    }

    /// 私钥路径非空时使用私钥认证，口令按 sessionKey 从钥匙串即时读取；
    /// 否则按会话主键读取密码。密码与口令都不进入控件、日志或持久化文件。
    public func connectRemote(host: String,
                              port: UInt16 = 22,
                              user: String,
                              sessionKey overrideKey: String? = nil,
                              credentialProvider overrideProvider: ((String) -> String?)? = nil,
                              privateKeyPath overrideKeyPath: String? = nil) async {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, !trimmedUser.isEmpty else {
            setStatus("请填写主机与用户名（如 10.0.0.1 / user）")
            return
        }
        let trimmedKeyPath = (overrideKeyPath ?? privateKeyPath)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedKeyPath, !trimmedKeyPath.isEmpty {
            keyPathField.stringValue = trimmedKeyPath
        }
        mode = .remote
        cleanupRemote()
        hostField.stringValue = trimmedHost
        portField.stringValue = String(port == 0 ? 22 : port)
        userField.stringValue = trimmedUser
        updateControls()

        let key = overrideKey ?? sessionKey
        let provider = overrideProvider ?? credentialProvider
        let config: SftpConfig
        if let trimmedKeyPath, !trimmedKeyPath.isEmpty {
            guard let key, !key.isEmpty else {
                setStatus("缺少会话主键，无法读取私钥口令")
                return
            }
            let passphrase: String?
            do {
                passphrase = try credentialStore.secret(kind: .keyPassphrase, forSession: key)
            } catch {
                setStatus("读取私钥口令失败：\(error.localizedDescription)")
                return
            }
            config = SftpConfig(host: trimmedHost, port: port == 0 ? 22 : port,
                                user: trimmedUser, privateKeyPath: trimmedKeyPath,
                                privateKeyPassphrase: passphrase,
                                connectTimeout: connectTimeout, idleTimeout: idleTimeout,
                                retryCount: retryCount)
        } else if agentCheck.state == .on {
            // ssh-agent：不读取钥匙串密码，由系统 ssh 使用 SSH_AUTH_SOCK 认证。
            config = SftpConfig(host: trimmedHost, port: port == 0 ? 22 : port,
                                user: trimmedUser, connectTimeout: connectTimeout, idleTimeout: idleTimeout,
                                retryCount: retryCount, useSSHAgent: true)
        } else {
            let password: String?
            if let provider {
                guard let key, !key.isEmpty else {
                    setStatus("缺少会话主键，无法读取凭据")
                    return
                }
                password = provider(key)
            } else if let key, !key.isEmpty {
                do {
                    password = try credentialStore.secret(kind: .password, forSession: key)
                } catch {
                    setStatus("读取钥匙串失败：\(error.localizedDescription)")
                    return
                }
            } else {
                setStatus("请设置 sessionKey 或凭据闭包")
                return
            }
            guard let password, !password.isEmpty else {
                setStatus("未找到该会话的凭据")
                return
            }
            config = SftpConfig(host: trimmedHost, port: port == 0 ? 22 : port,
                                user: trimmedUser, password: password,
                                connectTimeout: connectTimeout, idleTimeout: idleTimeout,
                                retryCount: retryCount)
        }

        let client = makeRemoteClient(config)
        client.onResumeVerification = { [weak self] verification in
            let text = "SFTP 续传：\(verification.message)"
            if Thread.isMainThread { self?.setStatus(text) }
            else { DispatchQueue.main.async { self?.setStatus(text) } }
        }
        let confirm = MXSSHReconnectController.defaultHostKeyConfirmation(host: trimmedHost)
        client.hostKeyPolicy = .custom { key in confirm(HostKeyFingerprint.sha256(of: key)) }
        client.hostKeyConfirmation = confirm
        // 跳板机确认用 hop 结构里的真实地址与登录用户组标签，避免把跳板误标成最终目标。
        client.hostKeyJumpConfirmation = { hop in
            let identity = hop.user.map { $0.isEmpty ? "" : "\($0)@" } ?? ""
            let address = hop.port == 22 ? hop.host : "\(hop.host):\(hop.port)"
            let jumpConfirm = MXSSHReconnectController.defaultHostKeyConfirmation(host: "\(identity)\(address)")
            return hop.keys.allSatisfy { jumpConfirm($0.fingerprint) }
        }
        client.resetCancellation()
        let generation = sessionGeneration
        busy = true
        activeRemoteClient = client
        updateControls()
        setStatus("正在连接 SFTP \(trimmedUser)@\(trimmedHost)…")
        let task = Task.detached { try await client.connect() }
        activeTask = task
        do {
            try await task.value
        } catch {
            Task.detached { client.disconnect() }
            await MainActor.run {
                guard self.sessionGeneration == generation else { return }
                self.finishBusy()
                self.updateControls()
                if Self.isCancellation(error) {
                    self.setStatus("已取消 SFTP 连接")
                } else {
                    self.setStatus("SFTP 连接失败：\(error.localizedDescription)")
                }
            }
            return
        }
        let accepted = await MainActor.run { () -> Bool in
            guard self.sessionGeneration == generation else {
                Task.detached { client.disconnect() }
                return false
            }
            self.remoteClient = client
            self.finishBusy()
            self.updateControls()
            self.setStatus("已连接 SFTP：\(trimmedUser)@\(trimmedHost)")
            return true
        }
        if accepted, sessionGeneration == generation, remoteClient === client {
            await reload(remotePath)
        }
    }

    public func reload(_ path: String) async {
        guard !busy, !listing else {
            setStatus("请等待当前操作完成")
            return
        }
        listing = true
        defer { listing = false }
        let targetMode = mode
        guard let client = activeClient else {
            setStatus("请先连接远程 SFTP")
            return
        }
        if let remote = client as? RemoteSftpClient {
            remote.resetCancellation()
        }
        let generation = sessionGeneration
        do {
            let list = try await Task.detached { try await client.listDirectory(path) }.value
            await MainActor.run {
                guard self.sessionGeneration == generation, self.mode == targetMode else { return }
                if targetMode == .local { self.localPath = path } else { self.remotePath = path }
                self.entries = list.sorted {
                    if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                self.pathField.stringValue = path
                self.tableView.reloadData()
                self.setStatus("SFTP \(targetMode == .local ? "本地" : "远程")：\(path)")
            }
        } catch {
            await MainActor.run {
                guard self.sessionGeneration == generation, self.mode == targetMode else { return }
                self.setStatus("SFTP 列目录失败：\(error.localizedDescription)")
            }
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let sftpError = error as? SftpError, case .cancelled = sftpError { return true }
        return false
    }

    private func runOperation(_ label: String,
                              client: SftpClientProtocol,
                              indeterminate: Bool,
                              refresh: Bool,
                              resultNote: (@Sendable () -> String?)? = nil,
                              history: ((MXTransferRecord.Phase, Int64, Int64?) -> Void)? = nil,
                              action: @escaping (SftpClientProtocol, ((Int64, Int64) -> Void)?) async throws -> Void) async {
        guard !busy, !listing else {
            setStatus("请等待当前操作完成")
            return
        }
        busy = true
        let remote = client as? RemoteSftpClient
        remote?.resetCancellation()
        activeRemoteClient = remote
        cancelButton.isHidden = remote == nil
        needsLayout = true
        startProgress(indeterminate: indeterminate)
        setStatus("\(label)…")
        let generation = sessionGeneration
        let tracker = SftpProgressTracker()
        let task = Task.detached {
            var lastTick = Date.distantPast
            let progress: ((Int64, Int64) -> Void)? = indeterminate ? nil : { done, total in
                tracker.update(done, total)
                let now = Date()
                guard done >= total || now.timeIntervalSince(lastTick) >= 0.08 else { return }
                lastTick = now
                Task { @MainActor in
                    guard self.sessionGeneration == generation else { return }
                    self.updateProgress(done, total)
                }
            }
            try await action(client, progress)
        }
        activeTask = task
        do {
            try await task.value
            let snapshot = tracker.snapshot
            history?(.completed, snapshot.done, snapshot.total)
            await MainActor.run {
                guard self.sessionGeneration == generation else { return }
                self.finishBusy()
                self.setStatus(resultNote?() ?? "\(label)完成")
            }
            if refresh, sessionGeneration == generation { await reload(currentPath) }
        } catch {
            let snapshot = tracker.snapshot
            history?(Self.isCancellation(error) ? .cancelled : .failed, snapshot.done, snapshot.total)
            await MainActor.run {
                guard self.sessionGeneration == generation else { return }
                self.finishBusy()
                if Self.isCancellation(error) {
                    self.setStatus("已取消 \(label)")
                } else {
                    self.setStatus("\(label)失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// 构造 SFTP 传输的最近记录写入回调：成功/取消/失败都记录源目标与字节数。
    private func sftpHistoryRecorder(direction: MXTransferRecord.Direction, fileName: String,
                                     destination: String, localPath: String,
                                     intent: SFTPTransferIntent) -> (MXTransferRecord.Phase, Int64, Int64?) -> Void {
        { phase, done, total in
            MXTransferHistory.shared.add(MXTransferRecord(
                direction: direction, phase: phase, fileName: fileName, destination: destination,
                transferredBytes: Int(done), expectedBytes: total.map(Int.init),
                files: [URL(fileURLWithPath: localPath)],
                sftp: intent, transferID: intent.transferID))
        }
    }

    /// 在已连接的远程会话上安全重试失败/已取消的 SFTP 传输：复用原连接，源与目标保持原样，重试前重新校验本地条件。
    public func retryTransfer(_ record: MXTransferRecord) {
        guard let intent = record.sftp else { return }
        guard mode == .remote, let client = remoteClient, client.isConnected else {
            setStatus("原 SFTP 连接已断开，请重新连接后重试")
            return
        }
        guard client.connectionID == intent.connectionID else {
            setStatus("原连接已重建，请重新发起传输")
            return
        }
        guard !busy, !listing else {
            setStatus("请等待当前操作完成")
            return
        }
        switch record.direction {
        case .sftpUpload: retryUpload(intent, client: client)
        case .sftpDownload: retryDownload(intent, client: client)
        default: break
        }
    }

    private func retryUpload(_ intent: SFTPTransferIntent, client: RemoteSftpClient) {
        let source = URL(fileURLWithPath: intent.localPath)
        guard FileManager.default.isReadableFile(atPath: source.path) else {
            setStatus("原源文件已不存在或无法读取：\(source.path)")
            return
        }
        // 重试是新的一次传输操作：新传输 ID，不与原尝试的记录合并。
        let retryIntent = SFTPTransferIntent(connectionID: intent.connectionID, transferID: UUID(),
                                             isDirectory: intent.isDirectory,
                                             remotePath: intent.remotePath, localPath: intent.localPath)
        let skipped = SftpSkipBox()
        Task {
            await runOperation("重试上传 \(source.lastPathComponent)", client: client,
                               indeterminate: false, refresh: mode == .remote,
                               resultNote: {
                                   let count = skipped.value.count
                                   return count == 0 ? nil : "上传完成，已跳过 \(count) 个符号链接"
                               },
                               history: sftpHistoryRecorder(direction: .sftpUpload, fileName: source.lastPathComponent,
                                                            destination: intent.remotePath, localPath: source.path,
                                                            intent: retryIntent)) { client, progress in
                skipped.set(try await SftpRecursiveTransfer.upload(source, client: client,
                                                                   into: intent.remotePath, progress: progress))
            }
        }
    }

    private func retryDownload(_ intent: SFTPTransferIntent, client: RemoteSftpClient) {
        let target = URL(fileURLWithPath: intent.localPath)
        let parent = target.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: parent.path) else {
            setStatus("原下载位置已不存在：\(parent.path)")
            return
        }
        // 与选择时的 safeLocalURL 约束一致：目标已存在且是符号链接时拒绝写入。
        if let attrs = try? FileManager.default.attributesOfItem(atPath: target.path),
           attrs[.type] as? FileAttributeType == .typeSymbolicLink {
            setStatus("下载目标是符号链接，拒绝写入：\(target.path)")
            return
        }
        if intent.isDirectory {
            let name = (intent.remotePath as NSString).lastPathComponent
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
                setStatus("原远程目录名无效，请重新选择下载目标")
                return
            }
            let retryIntent = SFTPTransferIntent(connectionID: intent.connectionID, transferID: UUID(),
                                                 isDirectory: true,
                                                 remotePath: intent.remotePath, localPath: target.path)
            let entry = SftpEntry(path: intent.remotePath, name: name, isDirectory: true)
            let skipped = SftpSkipBox()
            Task {
                await runOperation("重试下载目录 \(name)", client: client,
                                   indeterminate: false, refresh: false,
                                   resultNote: {
                                       let count = skipped.value.count
                                       return count == 0 ? nil : "下载完成，已跳过 \(count) 个符号链接"
                                   },
                                   history: sftpHistoryRecorder(direction: .sftpDownload, fileName: name,
                                                                destination: target.path, localPath: target.path,
                                                                intent: retryIntent)) { client, progress in
                    skipped.set(try await SftpRecursiveTransfer.download(entry, client: client,
                                                                         into: target, progress: progress))
                }
            }
        } else {
            let retryIntent = SFTPTransferIntent(connectionID: intent.connectionID, transferID: UUID(),
                                                 isDirectory: false,
                                                 remotePath: intent.remotePath, localPath: target.path)
            Task {
                await runOperation("重试下载 \(target.lastPathComponent)", client: client,
                                   indeterminate: false, refresh: false,
                                   history: sftpHistoryRecorder(direction: .sftpDownload, fileName: target.lastPathComponent,
                                                                destination: target.path, localPath: target.path,
                                                                intent: retryIntent)) { client, progress in
                    try await client.download(remote: intent.remotePath, local: target, progress: progress)
                }
            }
        }
    }

    private func selectedEntry() -> SftpEntry? {
        let row = tableView.selectedRow
        return entries.indices.contains(row) ? entries[row] : nil
    }

    private func joinedPath(_ directory: String, _ name: String) -> String {
        if directory.isEmpty || directory == "." { return name }
        if directory.hasSuffix("/") { return directory + name }
        return directory + "/" + name
    }

    private func parentPath(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    private func runModal(_ panel: NSSavePanel) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { continuation in
            if let window = window {
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            } else {
                continuation.resume(returning: panel.runModal())
            }
        }
    }

    private func showAlert(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { continuation in
            if let window = window {
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            } else {
                continuation.resume(returning: alert.runModal())
            }
        }
    }

    private func promptText(title: String, message: String, defaultValue: String = "") async -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 22))
        input.stringValue = defaultValue
        input.font = MXTheme.font(size: 11)
        box.addSubview(input)
        alert.accessoryView = box
        guard await showAlert(alert) == .alertFirstButtonReturn else { return nil }
        return input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func confirm(title: String, message: String) async -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        return await showAlert(alert) == .alertFirstButtonReturn
    }

    @objc private func modeChanged() {
        setMode(modeControl.selectedSegment == 1 ? .remote : .local)
    }

    @objc private func connectClicked() {
        if remoteClient != nil {
            disconnectRemote()
            return
        }
        guard let port = UInt16(portField.stringValue.trimmingCharacters(in: .whitespaces)) else {
            setStatus("端口无效（1–65535）")
            return
        }
        Task {
            await connectRemote(host: hostField.stringValue,
                                port: port,
                                user: userField.stringValue)
        }
    }

    @objc private func pathEntered() {
        let path = pathField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return }
        Task { await reload(path) }
    }

    @objc private func openEntry() {
        guard let entry = selectedEntry() else { return }
        if entry.isDirectory {
            Task { await reload(entry.path) }
        } else {
            setStatus("文件：\(entry.name)（\(entry.size) 字节）")
        }
    }

    @objc private func refreshClicked() {
        Task { await reload(currentPath) }
    }

    @objc private func cancelClicked() {
        guard busy, let client = activeRemoteClient else { return }
        client.cancel()
        activeTask?.cancel()
        setStatus("正在取消…")
    }

    @objc private func uploadClicked() {
        guard let client = remoteClient, client.isConnected else {
            setStatus("请先切换到远程模式并连接")
            return
        }
        let destination = remotePath
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "上传"
        if mode == .local, let entry = selectedEntry(), !entry.isDirectory {
            panel.directoryURL = URL(fileURLWithPath: entry.path).deletingLastPathComponent()
        }
        Task {
            guard await runModal(panel) == .OK, let url = panel.url else { return }
            let skipped = SftpSkipBox()
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let intent = SFTPTransferIntent(connectionID: client.connectionID ?? UUID(), transferID: UUID(),
                                            isDirectory: isDirectory, remotePath: destination, localPath: url.path)
            await runOperation("上传 \(url.lastPathComponent)", client: client,
                               indeterminate: false, refresh: mode == .remote,
                               resultNote: {
                                   let count = skipped.value.count
                                   return count == 0 ? nil : "上传完成，已跳过 \(count) 个符号链接"
                               },
                               history: sftpHistoryRecorder(direction: .sftpUpload, fileName: url.lastPathComponent,
                                                            destination: destination, localPath: url.path,
                                                            intent: intent)) { client, progress in
                skipped.set(try await SftpRecursiveTransfer.upload(url, client: client, into: destination, progress: progress))
            }
        }
    }

    @objc private func downloadClicked() {
        guard mode == .remote, let client = remoteClient, client.isConnected else {
            setStatus("请先连接远程 SFTP")
            return
        }
        guard let entry = selectedEntry() else {
            setStatus("请选择要下载的远程文件或目录")
            return
        }
        if entry.isSymbolicLink {
            setStatus("已跳过符号链接：\(entry.name)")
            return
        }
        if entry.isDirectory {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "选择保存位置"
            Task {
                guard await runModal(panel) == .OK, let dir = panel.url else { return }
                let target: URL
                do {
                    target = try SftpRecursiveTransfer.safeLocalURL(in: dir, childName: entry.name)
                } catch {
                    setStatus("无法下载：\(error.localizedDescription)")
                    return
                }
                let skipped = SftpSkipBox()
                let intent = SFTPTransferIntent(connectionID: client.connectionID ?? UUID(), transferID: UUID(),
                                                isDirectory: true, remotePath: entry.path, localPath: target.path)
                await runOperation("下载目录 \(entry.name)", client: client,
                                   indeterminate: false, refresh: false,
                                   resultNote: {
                                       let count = skipped.value.count
                                       return count == 0 ? nil : "下载完成，已跳过 \(count) 个符号链接"
                                   },
                                   history: sftpHistoryRecorder(direction: .sftpDownload, fileName: entry.name,
                                                                destination: target.path, localPath: target.path,
                                                                intent: intent)) { client, progress in
                    skipped.set(try await SftpRecursiveTransfer.download(entry, client: client, into: target, progress: progress))
                }
            }
        } else {
            let panel = NSSavePanel()
            let suggested = (entry.name as NSString).lastPathComponent
            panel.nameFieldStringValue = (suggested.isEmpty || suggested == "." || suggested == "..") ? "download" : suggested
            panel.prompt = "下载"
            Task {
                guard await runModal(panel) == .OK, let url = panel.url else { return }
                let intent = SFTPTransferIntent(connectionID: client.connectionID ?? UUID(), transferID: UUID(),
                                                isDirectory: false, remotePath: entry.path, localPath: url.path)
                await runOperation("下载 \(entry.name)", client: client,
                                   indeterminate: false, refresh: false,
                                   history: sftpHistoryRecorder(direction: .sftpDownload, fileName: entry.name,
                                                                destination: url.path, localPath: url.path,
                                                                intent: intent)) { client, progress in
                    try await client.download(remote: entry.path, local: url, progress: progress)
                }
            }
        }
    }

    @objc private func mkdirClicked() {
        guard mode == .remote, let client = remoteClient, client.isConnected else {
            setStatus("请先连接远程 SFTP")
            return
        }
        Task {
            guard let name = await promptText(title: "新建远程目录", message: "目录名（如 uploads）") else { return }
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                setStatus("目录名无效")
                return
            }
            let target = joinedPath(remotePath, name)
            await runOperation("新建目录 \(name)", client: client,
                               indeterminate: true, refresh: true) { client, _ in
                try await client.createDirectory(target)
            }
        }
    }

    @objc private func renameClicked() {
        guard let entry = selectedEntry(), let client = activeClient else {
            setStatus("请先选择条目")
            return
        }
        if mode == .remote && !(client.isConnected) {
            setStatus("请先连接远程 SFTP")
            return
        }
        Task {
            guard let name = await promptText(title: "重命名", message: "新名称", defaultValue: entry.name) else { return }
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                setStatus("名称无效")
                return
            }
            let target = joinedPath(parentPath(of: entry.path), name)
            await runOperation("重命名 \(entry.name)", client: client,
                               indeterminate: true, refresh: true) { client, _ in
                try await client.rename(from: entry.path, to: target)
            }
        }
    }

    @objc private func deleteClicked() {
        guard let entry = selectedEntry(), let client = activeClient else {
            setStatus("请先选择条目")
            return
        }
        if mode == .remote && !(client.isConnected) {
            setStatus("请先连接远程 SFTP")
            return
        }
        Task {
            guard await confirm(title: "删除 \(entry.name)？", message: "此操作不可撤销") else { return }
            await runOperation("删除 \(entry.name)", client: client,
                               indeterminate: true, refresh: true) { client, _ in
                try await client.remove(entry.path)
            }
        }
    }
}

extension MXSFTPPanelView: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = entries[row]
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView
            ?? NSTableCellView()
        cell.identifier = id
        let text = cell.textField ?? NSTextField(labelWithString: "")
        text.stringValue = entry.isDirectory ? "[目录] \(entry.name)" : entry.name
        text.font = MXTheme.font(size: 11)
        text.textColor = MXTheme.palette.treeText
        if cell.textField == nil {
            cell.textField = text
            cell.addSubview(text)
        }
        text.frame = NSRect(x: 4, y: 2, width: max(40, tableView.bounds.width - 8), height: 16)
        return cell
    }
}

/// 递归传输的目录规划与逐文件执行；不触碰视图状态，可在后台任务中安全调用。
enum MXSFTPPathError: LocalizedError, Equatable {
    case unsafeName(String)
    case symlink(String)

    var errorDescription: String? {
        switch self {
        case .unsafeName(let name): return "远端返回了不安全的文件名：\(name)"
        case .symlink(let name): return "目标路径包含符号链接，已拒绝写入：\(name)"
        }
    }
}

enum SftpRecursiveTransfer {
    struct RemoteItem {
        let remotePath: String
        let localURL: URL
        let size: Int64
    }

    struct LocalItem {
        let localURL: URL
        let remotePath: String
        let size: Int64
    }

    final class Accumulator {
        let total: Int64
        private let emit: ((Int64, Int64) -> Void)?

        init(total: Int64, emit: ((Int64, Int64) -> Void)?) {
            self.total = total
            self.emit = emit
        }

        func callback(completed: Int64) -> ((Int64, Int64) -> Void)? {
            guard let emit else { return nil }
            return { done, _ in emit(completed + done, max(self.total, completed + done)) }
        }

        func mark(_ completed: Int64) {
            if total > 0 { emit?(completed, total) }
        }
    }

    static func joined(_ directory: String, _ name: String) -> String {
        if directory.isEmpty || directory == "." { return name }
        if directory.hasSuffix("/") { return directory + name }
        return directory + "/" + name
    }

    /// 远端返回的名称只能落在用户选定的目录内：拒绝路径分隔符、`..` 与符号链接。
    static func safeLocalURL(in directory: URL, childName: String) throws -> URL {
        guard !childName.isEmpty, childName != ".", childName != "..",
              !childName.contains("/"), !childName.contains("\0"), !childName.hasPrefix("~") else {
            throw MXSFTPPathError.unsafeName(childName)
        }
        let base = directory.standardizedFileURL
        let target = base.appendingPathComponent(childName).standardizedFileURL
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard target.path.hasPrefix(prefix) else { throw MXSFTPPathError.unsafeName(childName) }
        // 逐级检查已存在的组件（含目标自身）：符号链接可能把写入引到目标目录之外。
        let components = Array(target.pathComponents.dropFirst(base.pathComponents.count))
        var cursor = base
        for component in components {
            cursor.appendPathComponent(component)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: cursor.path),
               attrs[.type] as? FileAttributeType == .typeSymbolicLink {
                throw MXSFTPPathError.symlink(component)
            }
        }
        return target
    }

    static func collectRemote(_ entry: SftpEntry, into localDir: URL,
                              client: SftpClientProtocol) async throws
        -> (directories: [URL], files: [RemoteItem], skipped: [String]) {
        // 符号链接一律不跟随：避免链接目标把内容或路径带出用户选定目录。
        if entry.isSymbolicLink { throw MXSFTPPathError.symlink(entry.name) }
        if !entry.isDirectory {
            return ([], [RemoteItem(remotePath: entry.path, localURL: localDir, size: entry.size)], [])
        }
        let children = try await client.listDirectory(entry.path)
        var directories = [localDir]
        var files: [RemoteItem] = []
        var skipped: [String] = []
        for child in children where child.name != "." && child.name != ".." {
            try Task.checkCancellation()
            if child.isSymbolicLink {
                skipped.append(child.name)
                continue
            }
            let target = try safeLocalURL(in: localDir, childName: child.name)
            let nested = try await collectRemote(child, into: target, client: client)
            directories.append(contentsOf: nested.directories)
            files.append(contentsOf: nested.files)
            skipped.append(contentsOf: nested.skipped.map { child.name + "/" + $0 })
        }
        return (directories, files, skipped)
    }

    static func collectLocal(_ url: URL, into remoteDir: String) throws
        -> (directories: [String], files: [LocalItem], skipped: [String]) {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if attrs[.type] as? FileAttributeType == .typeSymbolicLink {
            throw MXSFTPPathError.symlink(url.lastPathComponent)
        }
        let isDirectory = attrs[.type] as? FileAttributeType == .typeDirectory
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let target = joined(remoteDir, url.lastPathComponent)
        if !isDirectory {
            return ([], [LocalItem(localURL: url, remotePath: target, size: size)], [])
        }
        let children = try FileManager.default.contentsOfDirectory(atPath: url.path)
        var directories = [target]
        var files: [LocalItem] = []
        var skipped: [String] = []
        for name in children.sorted() {
            try Task.checkCancellation()
            let childURL = url.appendingPathComponent(name)
            let childAttrs = try FileManager.default.attributesOfItem(atPath: childURL.path)
            if childAttrs[.type] as? FileAttributeType == .typeSymbolicLink {
                skipped.append(name)
                continue
            }
            let nested = try collectLocal(childURL, into: target)
            directories.append(contentsOf: nested.directories)
            files.append(contentsOf: nested.files)
            skipped.append(contentsOf: nested.skipped.map { name + "/" + $0 })
        }
        return (directories, files, skipped)
    }

    static func ensureRemoteDirectory(_ path: String, client: SftpClientProtocol) async throws {
        do {
            try await client.createDirectory(path)
        } catch {
            // 目录可能已存在；只有能列目录才算确认，避免吞掉权限不足等真实错误。
            _ = try await client.listDirectory(path)
        }
    }

    /// 递归下载，返回被跳过的符号链接名称列表（不跟随链接）。
    @discardableResult
    static func download(_ entry: SftpEntry, client: SftpClientProtocol,
                         into localDir: URL, progress: ((Int64, Int64) -> Void)?) async throws -> [String] {
        let plan = try await collectRemote(entry, into: localDir, client: client)
        for dir in plan.directories {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let total = plan.files.reduce(Int64(0)) { $0 + $1.size }
        let accumulator = Accumulator(total: total, emit: progress)
        var completed: Int64 = 0
        for item in plan.files {
            try Task.checkCancellation()
            try await client.download(remote: item.remotePath, local: item.localURL,
                                      progress: accumulator.callback(completed: completed))
            completed += item.size
            accumulator.mark(completed)
        }
        return plan.skipped
    }

    /// 递归上传，返回被跳过的符号链接名称列表（不跟随链接）。
    @discardableResult
    static func upload(_ url: URL, client: SftpClientProtocol,
                       into remoteDir: String, progress: ((Int64, Int64) -> Void)?) async throws -> [String] {
        let plan = try collectLocal(url, into: remoteDir)
        for dir in plan.directories {
            try Task.checkCancellation()
            try await ensureRemoteDirectory(dir, client: client)
        }
        let total = plan.files.reduce(Int64(0)) { $0 + $1.size }
        let accumulator = Accumulator(total: total, emit: progress)
        var completed: Int64 = 0
        for item in plan.files {
            try Task.checkCancellation()
            try await client.upload(local: item.localURL, remote: item.remotePath,
                                    progress: accumulator.callback(completed: completed))
            completed += item.size
            accumulator.mark(completed)
        }
        return plan.skipped
    }
}

/// 把递归传输中被跳过的符号链接数量从后台任务带回主线程。
final class SftpSkipBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func set(_ value: [String]) {
        lock.lock()
        items = value
        lock.unlock()
    }
    var value: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// 传输结束线程回读最后一次进度，用于最近记录的字节数；后台进度回调与主线程快照并发安全。
final class SftpProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var doneValue: Int64 = 0
    private var totalValue: Int64?

    func update(_ done: Int64, _ total: Int64) {
        lock.lock()
        doneValue = done
        totalValue = total
        lock.unlock()
    }

    var snapshot: (done: Int64, total: Int64?) {
        lock.lock()
        defer { lock.unlock() }
        return (doneValue, totalValue)
    }
}
