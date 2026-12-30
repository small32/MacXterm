import AppKit
import CoreGraphics
import Foundation

// MARK: - 公共外观与控件辅助

private func mxLabel(_ text: String, size: CGFloat = 12, color: NSColor = MXTheme.palette.mainText) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = MXTheme.font(size: size)
    label.textColor = color
    label.lineBreakMode = .byWordWrapping
    label.maximumNumberOfLines = 3
    return label
}

private func mxField(_ placeholder: String = "", value: String = "", width: CGFloat = 220) -> NSTextField {
    let field = NSTextField(string: value)
    field.placeholderString = placeholder
    field.font = MXTheme.font(size: 12)
    field.textColor = MXTheme.palette.brightText
    field.backgroundColor = MXTheme.palette.main
    field.isBezeled = true
    field.bezelStyle = .roundedBezel
    field.focusRingType = .default
    field.widthAnchor.constraint(equalToConstant: width).isActive = true
    return field
}

private func mxButton(_ title: String, target: Any?, action: Selector) -> NSButton {
    let button = NSButton(title: title, target: target, action: action)
    button.bezelStyle = .rounded
    button.font = MXTheme.font(size: 12)
    button.attributedTitle = NSAttributedString(string: title, attributes: [
        .font: MXTheme.font(size: 12), .foregroundColor: MXTheme.palette.titleText
    ])
    return button
}

private func mxRow(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
    let row = NSStackView(views: views)
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = spacing
    row.translatesAutoresizingMaskIntoConstraints = false
    return row
}

private func mxHeader(icon: String, title: String) -> NSView {
    let row = mxRow([MXAssets.imageView(icon, size: NSSize(width: 24, height: 24)),
                     mxLabel(title, size: 14, color: MXTheme.palette.titleText)], spacing: 8)
    row.alignment = .centerY
    return row
}

private func mxScrollList(_ documentView: NSView, height: CGFloat = 170) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.scrollerStyle = .overlay
    scroll.documentView = documentView
    scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
    return scroll
}

public enum MXLongTailActionError: LocalizedError {
    case missingPane
    case missingDevice
    case serialConfirmationRequired
    case peerClosed
    case invalidHex

    public var errorDescription: String? {
        switch self {
        case .missingPane: return "未指定当前终端窗格"
        case .missingDevice: return "请先选择一个串口设备"
        case .serialConfirmationRequired: return "请先确认 TX–RX 回环接线正确"
        case .peerClosed: return "远端字节通道已关闭"
        case .invalidHex: return "远端数据不是有效的十六进制文本"
        }
    }
}

// MARK: - 面板基类

@MainActor
public class MXLongTailPanelController: NSWindowController, NSWindowDelegate {
    private static var retained: [ObjectIdentifier: MXLongTailPanelController] = [:]

    public init(title: String, size: NSSize, from window: NSWindow? = nil) {
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = title
        win.minSize = NSSize(width: 420, height: 380)
        win.contentView = NSView()
        win.contentView?.wantsLayer = true
        win.contentView?.layer?.backgroundColor = MXTheme.palette.panel.cgColor
        super.init(window: win)
        win.delegate = self
        if let parent = window {
            let origin = NSPoint(x: parent.frame.midX - size.width / 2,
                                 y: parent.frame.midY - size.height / 2)
            win.setFrameOrigin(origin)
        } else {
            win.center()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    public func present(from window: NSWindow? = nil) {
        Self.retained[ObjectIdentifier(self)] = self
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        Self.retained.removeValue(forKey: ObjectIdentifier(self))
        panelWillClose()
    }

    open func panelWillClose() {}

    fileprivate func rootStack(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window?.contentView else { return stack }
        content.addSubview(stack)
        let margin: CGFloat = 16
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: margin),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -margin)
        ])
        return stack
    }
}

// MARK: - 宏录制与回放

@MainActor
public final class MXMacroPanelController: MXLongTailPanelController {
    private var recorder = MacroRecorder()
    private var recordedMacro: TerminalMacro?
    private let manager: TabManager?
    public var currentPaneID: UUID?
    private var writer: ((String) -> Bool)?
    public var onStatus: ((String) -> Void)?

    private let inputField = mxField("逐条输入要录制的命令或文本", width: 340)
    private let sensitiveCheck = NSButton(checkboxWithTitle: "敏感（不录制）", target: nil, action: nil)
    private let statusLabel = mxLabel("尚未开始录制", size: 11, color: MXTheme.palette.secondary)

    public init(from window: NSWindow? = nil, manager: TabManager? = nil,
                paneID: UUID? = nil, writer: ((String) -> Bool)? = nil) {
        self.manager = manager
        self.currentPaneID = paneID
        self.writer = writer
        super.init(title: "终端宏", size: NSSize(width: 480, height: 280), from: window)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    public func updateTarget(paneID: UUID?, writer: ((String) -> Bool)? = nil) {
        currentPaneID = paneID
        if let writer { self.writer = writer }
        setStatus("当前窗格：\(paneID?.uuidString.prefix(8) ?? "未指定")")
    }

    private func buildUI() {
        let pane = mxLabel("回放目标窗格：\(currentPaneID?.uuidString.prefix(8) ?? "未指定")",
                           size: 11, color: MXTheme.palette.secondary)
        let buttons = mxRow([
            mxButton("开始录制", target: self, action: #selector(startRecording)),
            mxButton("记录输入", target: self, action: #selector(recordInput)),
            mxButton("停止", target: self, action: #selector(stopRecording)),
            mxButton("回放", target: self, action: #selector(replayMacro))
        ])
        let note = mxLabel("录制只接受此处显式提交的输入；勾选敏感的输入会被 MacroRecorder 忽略。",
                           size: 11, color: MXTheme.palette.secondary)
        _ = rootStack([
            mxHeader(icon: "star", title: "终端宏"),
            pane,
            mxRow([inputField, sensitiveCheck]),
            buttons,
            statusLabel,
            note
        ])
    }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
        onStatus?(text)
    }

    @objc private func startRecording() {
        recorder.start()
        setStatus("录制中：逐条输入并点击“记录输入”")
    }

    @objc private func recordInput() {
        guard recorder.isRecording else {
            setStatus("请先点击“开始录制”")
            return
        }
        let text = inputField.stringValue
        // MacroRecorder.record 只收集非敏感显式输入，不会读取终端键盘或输出。
        recorder.record(text, sensitive: sensitiveCheck.state == .on)
        inputField.stringValue = ""
        setStatus(sensitiveCheck.state == .on ? "已按敏感标记跳过该条输入" : "已记录 \(text.count) 个字符")
    }

    @objc private func stopRecording() {
        recordedMacro = recorder.stop()
        setStatus("已停止，共 \(recordedMacro?.steps.count ?? 0) 步")
    }

    @objc private func replayMacro() {
        guard let macro = recordedMacro, !macro.steps.isEmpty else {
            setStatus("暂无可回放的宏")
            return
        }
        Task { @MainActor in
            do {
                if let writer {
                    try await macro.play(send: writer)
                } else if let manager, let paneID = currentPaneID {
                    try await macro.play(in: manager, paneID: paneID)
                } else {
                    throw MXLongTailActionError.missingPane
                }
                setStatus("回放完成（\(macro.steps.count) 步）")
            } catch {
                setStatus("回放失败：\(error.localizedDescription)")
            }
        }
    }
}

// MARK: - 多重执行（明确多选）

@MainActor
public final class MXMultiExecPanelController: MXLongTailPanelController {
    private let targets: [UUID]
    private let writer: (String, UUID) -> Bool
    private var selected = Set<UUID>()
    private var buttons: [UUID: NSButton] = [:]
    public var onStatus: ((String) -> Void)?

    private let commandField = mxField("输入要发送到所选窗格的命令（不会自动广播）", width: 420)
    private let statusLabel = mxLabel("请勾选目标窗格", size: 11, color: MXTheme.palette.secondary)

    public init(from window: NSWindow? = nil, targets: [UUID],
                writer: @escaping (String, UUID) -> Bool) {
        self.targets = targets
        self.writer = writer
        super.init(title: "多重执行", size: NSSize(width: 520, height: 400), from: window)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func buildUI() {
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        list.translatesAutoresizingMaskIntoConstraints = false
        for (index, id) in targets.enumerated() {
            let button = NSButton(checkboxWithTitle: "窗格 #\(index + 1) · \(id.uuidString.prefix(8))",
                                  target: self, action: #selector(toggleTarget(_:)))
            button.font = MXTheme.terminalFont
            button.contentTintColor = MXTheme.palette.treeText
            button.identifier = NSUserInterfaceItemIdentifier(id.uuidString)
            buttons[id] = button
            list.addArrangedSubview(button)
        }
        if targets.isEmpty {
            list.addArrangedSubview(mxLabel("当前没有可选窗格", size: 11, color: MXTheme.palette.secondary))
        }
        list.widthAnchor.constraint(equalToConstant: 440).isActive = true
        let actions = mxRow([
            mxButton("全选", target: self, action: #selector(selectAllTargets)),
            mxButton("清空", target: self, action: #selector(clearSelection)),
            mxButton("发送到所选窗格", target: self, action: #selector(execute))
        ])
        _ = rootStack([
            mxHeader(icon: "knife", title: "多重执行"),
            mxLabel("仅向明确勾选的窗格逐格写入，不会自动广播。", size: 11, color: MXTheme.palette.secondary),
            mxScrollList(list),
            commandField,
            actions,
            statusLabel
        ])
    }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
        onStatus?(text)
    }

    @objc private func toggleTarget(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let id = UUID(uuidString: raw) else { return }
        if sender.state == .on { selected.insert(id) } else { selected.remove(id) }
        setStatus("已选 \(selected.count) / \(targets.count) 个窗格")
    }

    @objc private func selectAllTargets() {
        selected = Set(targets)
        for (id, button) in buttons { button.state = selected.contains(id) ? .on : .off }
        setStatus("已选 \(selected.count) / \(targets.count) 个窗格")
    }

    @objc private func clearSelection() {
        selected.removeAll()
        for button in buttons.values { button.state = .off }
        setStatus("已清空选择")
    }

    @objc private func execute() {
        let command = commandField.stringValue
        guard !command.isEmpty else {
            setStatus("请输入命令")
            return
        }
        let ordered = targets.filter { selected.contains($0) }
        guard !ordered.isEmpty else {
            setStatus("请至少勾选一个目标窗格")
            return
        }
        let payload = command.hasSuffix("\n") ? command : command + "\n"
        let delivered = ordered.filter { writer(payload, $0) }
        setStatus("已提交 \(delivered.count) / \(ordered.count) 个窗格（写入成功不代表命令执行成功）")
    }
}

// MARK: - SSH 端口转发

@MainActor
public final class MXForwardingPanelController: MXLongTailPanelController {
    private static var backgroundPanels: [UUID: MXForwardingPanelController] = [:]
    private var session: SSHForwardingSession?
    private var backgroundToken: UUID?
    private var monitor: Timer?
    public var onStatus: ((String) -> Void)?

    private let hostField = mxField("10.0.0.1", value: "10.0.0.1", width: 180)
    private let portField = mxField("22", value: "22", width: 70)
    private let userField = mxField("user", value: "user", width: 110)
    private let authPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let keyField = mxField("/path/to/id_ed25519（无口令私钥）", width: 300)
    private let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let listenField = mxField("1080", value: "1080", width: 90)
    private let targetHostField = mxField("10.0.0.1", value: "10.0.0.1", width: 180)
    private let targetPortField = mxField("80", value: "80", width: 90)
    private let statusLabel = mxLabel("未启动", size: 11, color: MXTheme.palette.secondary)

    public init(from window: NSWindow? = nil) {
        super.init(title: "SSH 端口转发", size: NSSize(width: 500, height: 420), from: window)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func buildUI() {
        authPopup.addItems(withTitles: ["ssh-agent", "无口令私钥"])
        authPopup.target = self
        authPopup.action = #selector(authChanged)
        modePopup.addItems(withTitles: ["本地转发 -L", "远程转发 -R", "动态转发 -D"])
        modePopup.target = self
        modePopup.action = #selector(modeChanged)
        keyField.isEnabled = false

        let buttons = mxRow([
            mxButton("启动转发", target: self, action: #selector(startForwarding)),
            mxButton("停止", target: self, action: #selector(stopForwarding))
        ])
        _ = rootStack([
            mxHeader(icon: "plane", title: "SSH 端口转发"),
            mxRow([mxLabel("服务器", size: 11), hostField, mxLabel("端口", size: 11), portField,
                   mxLabel("用户", size: 11), userField]),
            mxRow([mxLabel("认证", size: 11), authPopup, keyField]),
            mxRow([mxLabel("类型", size: 11), modePopup]),
            mxRow([mxLabel("本地监听端口", size: 11), listenField,
                   mxLabel("目标主机", size: 11), targetHostField,
                   mxLabel("目标端口", size: 11), targetPortField]),
            buttons,
            statusLabel,
            mxLabel("仅支持 ssh-agent 或无口令私钥：SSHForwarding 不接受密码认证。进程存活不代表服务端已接受转发。",
                    size: 11, color: MXTheme.palette.secondary)
        ])
    }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
        onStatus?(text)
    }

    @objc private func authChanged() {
        keyField.isEnabled = authPopup.indexOfSelectedItem == 1
    }

    @objc private func modeChanged() {
        let isDynamic = modePopup.indexOfSelectedItem == 2
        targetHostField.isEnabled = !isDynamic
        targetPortField.isEnabled = !isDynamic
    }

    @objc private func startForwarding() {
        guard session == nil else {
            setStatus("转发已在运行，请先停止")
            return
        }
        guard let sshPort = UInt16(portField.stringValue), sshPort > 0,
              let listen = UInt16(listenField.stringValue), listen > 0 else {
            setStatus("端口必须是 1–65535 的整数")
            return
        }
        // SSHForwarding.arguments(for:) 只接受 .custom（借助 SSH_AUTH_SOCK 的 agent）
        // 或 .privateKey(path, nil)，密码认证会直接抛出 unsupportedAuthentication。
        let auth: SSHAuthMethod
        if authPopup.indexOfSelectedItem == 1 {
            let path = keyField.stringValue.trimmingCharacters(in: .whitespaces)
            guard path.hasPrefix("/") else {
                setStatus("私钥需填写绝对路径")
                return
            }
            auth = .privateKey(path: path, passphrase: nil)
        } else {
            auth = .custom
        }
        let config = SSHConfig(host: hostField.stringValue.trimmingCharacters(in: .whitespaces),
                               port: sshPort,
                               user: userField.stringValue.trimmingCharacters(in: .whitespaces),
                               authMethod: auth)
        let forward: SSHForward
        switch modePopup.indexOfSelectedItem {
        case 0:
            guard let targetPort = UInt16(targetPortField.stringValue), targetPort > 0 else {
                setStatus("目标端口无效")
                return
            }
            forward = .local(listen: listen,
                             host: targetHostField.stringValue.trimmingCharacters(in: .whitespaces),
                             port: targetPort)
        case 1:
            guard let targetPort = UInt16(targetPortField.stringValue), targetPort > 0 else {
                setStatus("目标端口无效")
                return
            }
            forward = .remote(listen: listen,
                              host: targetHostField.stringValue.trimmingCharacters(in: .whitespaces),
                              port: targetPort)
        default:
            forward = .dynamic(listen: listen)
        }
        do {
            session = try SSHForwardingSession(config: config, forward: forward)
            backgroundToken = UUID()
            setStatus("已启动 \(config.user)@\(config.host)（关闭面板不会中断转发）")
            monitor?.invalidate()
            monitor = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    guard let current = self.session, !current.isRunning else { return }
                    if let token = self.backgroundToken { Self.backgroundPanels.removeValue(forKey: token) }
                    self.session = nil
                    self.setStatus("转发进程已退出（状态 \(current.exitStatus.map(String.init) ?? "-")）")
                }
            }
        } catch {
            setStatus("启动失败：\(error.localizedDescription)")
        }
    }

    @objc private func stopForwarding() {
        monitor?.invalidate()
        monitor = nil
        if let token = backgroundToken { Self.backgroundPanels.removeValue(forKey: token) }
        session?.stop()
        session = nil
        setStatus("已停止")
    }

    public override func panelWillClose() {
        // 关闭面板后继续持有控制器，避免 SSHForwardingSession deinit 终止转发。
        if let token = backgroundToken, session != nil {
            Self.backgroundPanels[token] = self
        } else {
            monitor?.invalidate()
            monitor = nil
        }
    }
}

// MARK: - 串口

@MainActor
public final class MXSerialPanelController: MXLongTailPanelController {
    private var devices: [String] = []
    private var port: SerialPort?
    public var onStatus: ((String) -> Void)?

    private let devicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let baudPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let dataBitsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let stopBitsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let parityPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let flowPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let loopbackCheck = NSButton(checkboxWithTitle: "我已确认 TX–RX 回环接线正确",
                                         target: nil, action: nil)
    private let zModemCheck = NSButton(checkboxWithTitle: "启用 ZModem 自动接管（需本机 lrzsz）",
                                       target: nil, action: nil)
    private var zModemBridge: ZModemSerialBridge?
    private var zModemTimer: DispatchSourceTimer?
    private let zModemWriteQueue = DispatchQueue(label: "MacXterm.Serial.ZModemWrite", qos: .userInitiated)
    /// 串口通道的稳定标识：发送授权只绑定到它，绝不借用其他终端窗格的授权。
    private let serialChannelID = UUID()
    /// 供测试断言串口通道授权归属；生产路径不读取。
    var serialChannelIdentifier: UUID { serialChannelID }
    private let sendField = mxField("回环测试数据（可选）", width: 260)
    private let zModemSendFileLabel = mxLabel("未选择发送文件", size: 11, color: MXTheme.palette.secondary)
    /// 可注入的文件选择器（测试用）；nil 时走真实 NSOpenPanel。
    var localFilePicker: (() -> URL?)?
    private let outputView = NSTextView()
    private let statusLabel = mxLabel("未打开设备", size: 11, color: MXTheme.palette.secondary)
    private lazy var openButton = mxButton("打开串口", target: self, action: #selector(openPort))
    private lazy var closeButton = mxButton("关闭串口", target: self, action: #selector(closePort))

    public init(from window: NSWindow? = nil) {
        super.init(title: "串口连接", size: NSSize(width: 540, height: 460), from: window)
        buildUI()
        refreshDevices()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func buildUI() {
        devicePopup.widthAnchor.constraint(equalToConstant: 420).isActive = true
        devicePopup.target = self
        devicePopup.action = #selector(updateControls)
        baudPopup.addItems(withTitles: ["9600", "19200", "38400", "57600", "115200", "230400", "460800", "921600"])
        baudPopup.selectItem(withTitle: "115200")
        dataBitsPopup.addItems(withTitles: ["8", "7", "6", "5"])
        stopBitsPopup.addItems(withTitles: ["1", "2"])
        parityPopup.addItems(withTitles: ["无", "奇", "偶"])
        flowPopup.addItems(withTitles: ["无", "RTS/CTS", "XON/XOFF"])
        loopbackCheck.target = self
        loopbackCheck.action = #selector(updateControls)

        outputView.isEditable = false
        outputView.isSelectable = true
        outputView.font = MXTheme.terminalFont
        outputView.textColor = MXTheme.palette.mainText
        outputView.backgroundColor = MXTheme.palette.terminal
        outputView.textContainerInset = NSSize(width: 6, height: 6)
        let scroll = mxScrollList(outputView, height: 130)
        scroll.drawsBackground = true
        scroll.backgroundColor = MXTheme.palette.terminal

        _ = rootStack([
            mxHeader(icon: "keybox", title: "串口连接"),
            mxRow([mxButton("刷新设备", target: self, action: #selector(refreshDevices)), devicePopup]),
            mxRow([mxLabel("波特率", size: 11), baudPopup,
                   mxLabel("数据位", size: 11), dataBitsPopup,
                   mxLabel("停止位", size: 11), stopBitsPopup,
                   mxLabel("校验", size: 11), parityPopup,
                   mxLabel("流控", size: 11), flowPopup]),
            loopbackCheck,
            zModemCheck,
            mxRow([mxLabel("ZModem 发送文件", size: 11),
                   mxButton("选择…", target: self, action: #selector(chooseSerialSendFile)),
                   zModemSendFileLabel]),
            mxRow([openButton, closeButton, sendField,
                   mxButton("发送", target: self, action: #selector(sendTest))]),
            scroll,
            statusLabel,
            mxLabel("只枚举 /dev 下的候选设备，不会自动打开；打开需要明确选设备并勾选 TX–RX 回环确认。",
                    size: 11, color: MXTheme.palette.secondary)
        ])
        updateControls()
    }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
        onStatus?(text)
    }

    @objc private func refreshDevices() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        // SerialPort.init(path:) 仅允许 /dev/cu.*、/dev/tty.*、/dev/ttys* 且不含Sub目录。
        devices = names.filter { $0.hasPrefix("cu.") || $0.hasPrefix("tty.") || $0.hasPrefix("ttys") }
            .map { "/dev/" + $0 }
            .sorted()
        devicePopup.removeAllItems()
        devicePopup.addItem(withTitle: "请选择串口设备")
        devicePopup.addItems(withTitles: devices)
        devicePopup.selectItem(at: 0)
        updateControls()
        setStatus("已枚举 \(devices.count) 个候选设备，未打开任何设备")
    }

    @objc private func updateControls() {
        let hasDevice = devicePopup.indexOfSelectedItem > 0
        let confirmed = loopbackCheck.state == .on
        openButton.isEnabled = port == nil && hasDevice && confirmed
        closeButton.isEnabled = port != nil
        sendField.isEnabled = port != nil
        zModemCheck.isEnabled = port == nil
    }

    private func selectedConfiguration() -> SerialConfiguration {
        var config = SerialConfiguration()
        config.baudRate = Int(baudPopup.titleOfSelectedItem ?? "115200") ?? 115200
        config.dataBits = Int(dataBitsPopup.titleOfSelectedItem ?? "8") ?? 8
        config.stopBits = Int(stopBitsPopup.titleOfSelectedItem ?? "1") ?? 1
        switch parityPopup.indexOfSelectedItem {
        case 1: config.parity = .odd
        case 2: config.parity = .even
        default: config.parity = .none
        }
        switch flowPopup.indexOfSelectedItem {
        case 1: config.flowControl = .rtsCts
        case 2: config.flowControl = .xonXoff
        default: config.flowControl = .none
        }
        return config
    }

    @objc private func openPort() {
        guard port == nil else { return }
        guard devicePopup.indexOfSelectedItem > 0 else {
            setStatus(MXLongTailActionError.missingDevice.localizedDescription)
            return
        }
        guard loopbackCheck.state == .on else {
            setStatus(MXLongTailActionError.serialConfirmationRequired.localizedDescription)
            return
        }
        let path = devices[devicePopup.indexOfSelectedItem - 1]
        let config = selectedConfiguration()
        do {
            let bridge: ZModemSerialBridge?
            if zModemCheck.state == .on {
                var autoConfig = ZModemAutoConfiguration()
                autoConfig.receiveDirectory = { try ZModemAutoSession.defaultReceiveDirectory() }
                // 发送文件必须由串口面板显式选择并只授权给串口通道本身；
                // 不借用其他终端窗格的授权（firstValidAuthorization 的随机取用已移除）。
                let channelID = serialChannelID
                autoConfig.sendAuthorization = { ZModemSendSourceStore.shared.authorization(for: channelID, destination: "串口") }
                autoConfig.commitSendAuthorization = { ZModemSendSourceStore.shared.consumeAuthorization($0) }
                autoConfig.restoreSendAuthorization = { ZModemSendSourceStore.shared.restoreAuthorization($0) }
                bridge = ZModemSerialBridge(
                    writeToSerial: { [weak self] data in
                        guard let self, let port = self.port else { return false }
                        // 在专用串行队列写满整帧，避免低波特率 EAGAIN 截断 ZMODEM 二进制或阻塞 UI。
                        self.zModemWriteQueue.async { [weak self] in
                            guard port.writeAll(data) else {
                                // 背压超时/端口已关闭：立即中止自动接管会话，不让对端空等到超时。
                                // 仅当端口仍是当前打开的那个才生效，避免旧连接的写失败影响新会话。
                                DispatchQueue.main.async {
                                    guard let self, self.port === port else { return }
                                    self.zModemBridge?.noteTransportWriteFailure()
                                }
                                return
                            }
                        }
                        return true
                    },
                    onTerminal: { [weak self] data in
                        DispatchQueue.main.async { self?.appendOutput(data) }
                    },
                    onStatus: { [weak self] text in
                        DispatchQueue.main.async { self?.setStatus(text) }
                    },
                    configuration: autoConfig
                )
            } else {
                bridge = nil
            }
            zModemBridge = bridge
            port = try SerialPort(path: path, configuration: config,
                                  onOutput: { [weak self] data in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let bridge = self.zModemBridge { bridge.accept(data) }
                    else { self.appendOutput(data) }
                }
            }, onClose: { [weak self] error in
                DispatchQueue.main.async {
                    self?.stopZModemBridge()
                    self?.port = nil
                    self?.updateControls()
                    self?.setStatus(error == nil ? "串口已关闭" : "串口异常关闭：\(error!.localizedDescription)")
                }
            })
            if bridge != nil { startZModemBridgeTimer() }
            setStatus("已打开 \(path) · \(config.baudRate) baud\(bridge == nil ? "" : " · ZModem 自动接管已启用")")
            updateControls()
        } catch {
            setStatus("打开失败：\(error.localizedDescription)")
        }
    }

    private func startZModemBridgeTimer() {
        stopZModemBridgeTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { [weak self] in self?.zModemBridge?.expireTailIfNeeded() }
        zModemTimer = timer
        timer.resume()
    }

    private func stopZModemBridgeTimer() {
        zModemTimer?.cancel()
        zModemTimer = nil
    }

    private func stopZModemBridge() {
        stopZModemBridgeTimer()
        zModemBridge?.cancel()
        zModemBridge = nil
        // 通道关闭即撤销串口通道的待用授权，避免遗留文件在之后被远端 rz 触发发送。
        ZModemSendSourceStore.shared.revoke(paneID: serialChannelID)
        zModemSendFileLabel.stringValue = "未选择发送文件"
    }

    /// 内部可见性供回归测试注入 localFilePicker 后直接调用。
    @objc func chooseSerialSendFile() {
        let selected: URL?
        if let localFilePicker {
            selected = localFilePicker()
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            selected = panel.runModal() == .OK ? panel.url : nil
        }
        guard let url = selected, url.isFileURL else { return }
        // 只授权给串口通道本身（短期、一次性）；其他窗格/主机的授权不会被串口借用。
        ZModemSendSourceStore.shared.authorize(paneID: serialChannelID, file: url, destination: "串口")
        zModemSendFileLabel.stringValue = url.lastPathComponent
        setStatus("已选择串口发送文件：\(url.lastPathComponent)（5 分钟内有效，对端 rz 触发后一次性消费）")
    }

    @objc private func closePort() {
        let wasOpen = port != nil
        stopZModemBridge()
        port?.close()
        port = nil
        updateControls()
        if wasOpen { setStatus("已关闭串口") }
    }

    @objc private func sendTest() {
        guard let port else { return }
        let text = sendField.stringValue
        guard !text.isEmpty else { return }
        do {
            let written = try port.write(Data((text + "\n").utf8))
            setStatus("已写入 \(written) 字节")
            sendField.stringValue = ""
        } catch {
            setStatus("写入失败：\(error.localizedDescription)")
        }
    }

    private func appendOutput(_ data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        outputView.textStorage?.append(NSAttributedString(string: text, attributes: [
            .font: MXTheme.terminalFont, .foregroundColor: MXTheme.palette.mainText
        ]))
        if let storage = outputView.textStorage, storage.length > 16_384 {
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length - 16_384))
        }
        outputView.scrollToEndOfDocument(nil)
    }

    public override func panelWillClose() { closePort() }
}

// MARK: - ZModem 字节通道适配与面板

/// ZModemTransfer 只负责本地暂存、沙箱 sz/rz 进程与字节泵，不持有 SSH/PTY 通道；
/// 由调用方注入收发闭包把字节接到真实远端会话。
public struct MXZModemTransport {
    public let writeToPeer: (Data) -> Bool
    public let setPeerDataHandler: (@escaping (Data?) -> Void) -> Void

    public init(writeToPeer: @escaping (Data) -> Bool,
                setPeerDataHandler: @escaping (@escaping (Data?) -> Void) -> Void) {
        self.writeToPeer = writeToPeer
        self.setPeerDataHandler = setPeerDataHandler
    }
}

private final class MXPeerHandlerBox {
    private let lock = NSLock()
    private var handler: ((Data?) -> Void)?
    func set(_ handler: @escaping (Data?) -> Void) {
        lock.withLock { self.handler = handler }
    }
    func get() -> ((Data?) -> Void)? {
        lock.withLock { handler }
    }
}

private final class MXZModemRunner {
    private let transfer: any ZModemEngine
    private let writeToPeer: (Data) -> Bool
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "MacXterm.ZModem.panel.writer")
    private var finished = false
    private var cancelled = false
    private var firstError: Error?
    private var outbound = 0
    private var inbound = 0
    private let onProgress: (Int, Int) -> Void
    private let onSuccess: ([URL]) -> Void
    private let onFailure: (Error) -> Void

    init(transfer: any ZModemEngine, transport: MXZModemTransport,
         onProgress: @escaping (Int, Int) -> Void,
         onSuccess: @escaping ([URL]) -> Void,
         onFailure: @escaping (Error) -> Void) {
        self.transfer = transfer
        self.writeToPeer = transport.writeToPeer
        self.onProgress = onProgress
        self.onSuccess = onSuccess
        self.onFailure = onFailure
        transport.setPeerDataHandler { [weak self] data in
            self?.writer.async { [weak self] in self?.receive(data) }
        }
    }

    func start() {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                while true {
                    if self.isCancelled { break }
                    guard let chunk = try self.transfer.readForPeer() else { break }
                    self.addOutbound(chunk.count)
                    guard self.writeToPeer(chunk) else {
                        self.endRead(MXLongTailActionError.peerClosed)
                        return
                    }
                }
                self.endRead(nil)
            } catch {
                self.endRead(error)
            }
        }
    }

    func cancel() {
        lock.withLock { cancelled = true }
        transfer.cancel()
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    private func receive(_ data: Data?) {
        guard !lock.withLock({ cancelled || finished }) else { return }
        guard let data else {
            failWrite(MXLongTailActionError.peerClosed)
            return
        }
        do {
            try transfer.writeFromPeer(data)
            let total = lock.withLock { inbound += data.count; return (outbound, inbound) }
            onProgress(total.0, total.1)
        } catch {
            failWrite(error)
        }
    }

    private func addOutbound(_ count: Int) {
        let total = lock.withLock { outbound += count; return (outbound, inbound) }
        onProgress(total.0, total.1)
    }

    private func endRead(_ error: Error?) {
        lock.withLock {
            if let error, firstError == nil { firstError = error }
            finished = true
        }
        // 手工中继没有独立的对端 EOF；输出排空后，在所有在途写操作之后关闭输入。
        writer.async { self.finalize() }
    }

    private func failWrite(_ error: Error) {
        lock.withLock { if firstError == nil { firstError = error } }
        transfer.cancel()
    }

    private func finalize() {
        let error = lock.withLock { firstError }
        if isCancelled {
            _ = try? transfer.finish()
            return
        }
        if let error {
            transfer.cancel()
            _ = try? transfer.finish()
            onFailure(error)
            return
        }
        do {
            // finish 必须在输出排空后仅调用一次，且仅在退出成功时发布完整文件。
            onSuccess(try transfer.finish())
        } catch {
            onFailure(error)
        }
    }
}

@MainActor
public final class MXZModemPanelController: MXLongTailPanelController {
    private let injectedTransport: MXZModemTransport?
    private let handlerBox = MXPeerHandlerBox()
    private var runner: MXZModemRunner?
    private var transferID: UUID?
    var makeEngine: (ZModemTransfer.Direction) throws -> any ZModemEngine = { try ZModemTransfer($0) }
    public var onStatus: ((String) -> Void)?
    /// 当前目标终端窗格（与发送授权绑定）；宿主在 showZModem 时传入，nil 时选择只回填路径不授权。
    public var targetPaneID: UUID?
    public var targetDestination: String = "本地终端"
    /// 面板选择发送文件后通知宿主记录该窗格的确认候选（仅用于之后授权过期/消费后的重新确认，不构成授权）。
    public var onSendFileSelected: ((UUID, URL) -> Void)?
    /// 供测试注入授权存储；生产为 shared。
    var sendStore: ZModemSendSourceStore = .shared

    private let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let localField = mxField("/path/to/local/file（发送）或目录（接收）", width: 380)
    private let remoteField = mxField("/remote/path", value: "/remote/path", width: 380)
    private let manualBox = NSStackView()
    private let hexField = mxField("远端返回字节（十六进制，可含空格）", width: 380)
    private let outboundView = NSTextView()
    private let progress = NSProgressIndicator()
    private let progressLabel = mxLabel("待启动", size: 11, color: MXTheme.palette.secondary)
    private let statusLabel = mxLabel("请选择本地文件/目录", size: 11, color: MXTheme.palette.secondary)
    /// 测试可注入文件选择结果；生产环境为 nil 时弹 NSOpenPanel。
    var localFilePicker: ((_ allowFiles: Bool) -> URL?)?
    private lazy var startButton = mxButton("开始传输", target: self, action: #selector(startTransfer))
    private lazy var cancelButton = mxButton("取消", target: self, action: #selector(cancelTransfer))

    public init(from window: NSWindow? = nil, transport: MXZModemTransport? = nil) {
        self.injectedTransport = transport
        super.init(title: "ZModem 文件传输", size: NSSize(width: 540, height: 520), from: window)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private var effectiveTransport: MXZModemTransport {
        if let injectedTransport { return injectedTransport }
        // 未注入 SSH/PTY 通道时提供显式十六进制手工中继，保持完整 ZModemTransfer 调用链。
        return MXZModemTransport(
            writeToPeer: { [weak self] data in
                guard let self else { return false }
                DispatchQueue.main.async { self.appendOutbound(data) }
                return true
            },
            setPeerDataHandler: { [weak self] handler in
                self?.handlerBox.set(handler)
            }
        )
    }

    private func buildUI() {
        modePopup.addItems(withTitles: ["发送文件 (sz)", "接收文件 (rz)"])
        modePopup.target = self
        modePopup.action = #selector(modeChanged)
        cancelButton.isEnabled = false

        outboundView.isEditable = false
        outboundView.font = MXTheme.terminalFont
        outboundView.textColor = MXTheme.palette.mainText
        outboundView.backgroundColor = MXTheme.palette.terminal
        outboundView.textContainerInset = NSSize(width: 6, height: 4)
        let outboundScroll = mxScrollList(outboundView, height: 90)
        outboundScroll.drawsBackground = true
        outboundScroll.backgroundColor = MXTheme.palette.terminal

        progress.style = .bar
        progress.minValue = 0
        progress.maxValue = 1
        progress.doubleValue = 0
        progress.widthAnchor.constraint(equalToConstant: 420).isActive = true

        manualBox.orientation = .vertical
        manualBox.alignment = .leading
        manualBox.spacing = 6
        manualBox.addArrangedSubview(mxLabel("未接入远端通道：将下方字节粘贴到远端 sz/rz，再把远端响应以十六进制送回。",
                                             size: 11, color: MXTheme.palette.amber))
        manualBox.addArrangedSubview(outboundScroll)
        manualBox.addArrangedSubview(mxRow([hexField, mxButton("送入 ZModem", target: self, action: #selector(feedHex))]))
        manualBox.translatesAutoresizingMaskIntoConstraints = false
        manualBox.isHidden = injectedTransport != nil

        _ = rootStack([
            mxHeader(icon: "folder", title: "ZModem 文件传输"),
            mxRow([mxLabel("方向", size: 11), modePopup]),
            mxRow([mxLabel("本地", size: 11), localField,
                   mxButton("选择…", target: self, action: #selector(chooseLocal))]),
            mxRow([mxLabel("远端路径", size: 11), remoteField]),
            mxRow([startButton, cancelButton]),
            progress,
            progressLabel,
            manualBox,
            statusLabel,
            mxLabel("需要 Homebrew lrzsz 与 /usr/bin/sandbox-exec；远端路径用于提示在远端会话切换目录后启动 sz/rz。",
                    size: 11, color: MXTheme.palette.secondary)
        ])
    }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
        onStatus?(text)
    }

    @objc private func modeChanged() {
        localField.stringValue = ""
    }

    /// 测试/内部切换方向：true 为发送文件，false 为接收目录。
    func selectDirection(send: Bool) {
        modePopup.selectItem(at: send ? 0 : 1)
        modeChanged()
    }

    @objc func chooseLocal() {
        let sendsFile = modePopup.indexOfSelectedItem == 0
        let selected: URL?
        if let localFilePicker {
            selected = localFilePicker(sendsFile)
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = sendsFile
            panel.canChooseDirectories = !sendsFile
            panel.allowsMultipleSelection = false
            selected = panel.runModal() == .OK ? panel.url : nil
        }
        guard let url = selected else { return }
        localField.stringValue = url.path
        if sendsFile && url.isFileURL, let paneID = targetPaneID {
            // 只授权给当前选中的终端窗格（短期、一次性），其他标签/分屏/主机不会收到该文件。
            sendStore.authorize(paneID: paneID, file: url, destination: targetDestination)
            onSendFileSelected?(paneID, url)
        }
    }

    @objc private func startTransfer() {
        guard runner == nil else { return }
        let path = localField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else {
            setStatus("请选择本地文件或接收目录")
            return
        }
        let url = URL(fileURLWithPath: path)
        let direction: ZModemTransfer.Direction = modePopup.indexOfSelectedItem == 0
            ? .send(url) : .receive(into: url)
        do {
            let engine = try makeEngine(direction)
            let id = UUID()
            transferID = id
            runner = MXZModemRunner(
                transfer: engine,
                transport: effectiveTransport,
                onProgress: { [weak self] outBytes, inBytes in
                    DispatchQueue.main.async {
                        guard self?.transferID == id else { return }
                        self?.progress.isIndeterminate = false
                        self?.progress.doubleValue = min(1, Double(outBytes + inBytes) / 65_536)
                        self?.progressLabel.stringValue = "↗ \(outBytes) 字节 · ↙ \(inBytes) 字节"
                    }
                },
                onSuccess: { [weak self] files in
                    DispatchQueue.main.async {
                        guard self?.transferID == id else { return }
                        self?.transferID = nil
                        self?.runner = nil
                        self?.finishUI()
                        self?.setStatus("传输完成，已发布 \(files.count) 个文件：\(files.map(\.lastPathComponent).joined(separator: "、"))")
                    }
                },
                onFailure: { [weak self] error in
                    DispatchQueue.main.async {
                        guard self?.transferID == id else { return }
                        self?.transferID = nil
                        self?.runner = nil
                        self?.finishUI()
                        self?.setStatus("传输失败：\(error.localizedDescription)")
                    }
                }
            )
            startButton.isEnabled = false
            cancelButton.isEnabled = true
            progress.isIndeterminate = true
            progress.startAnimation(nil)
            progressLabel.stringValue = "传输中…"
            setStatus("已启动 \(remoteField.stringValue) 对应的 ZModem 传输")
            runner?.start()
            // 手工/面板直连发送不授予任何终端自动发送权限；发送文件仅存在于本次面板会话。
        } catch {
            setStatus("启动失败：\(error.localizedDescription)")
        }
    }

    @objc private func cancelTransfer() {
        guard let runner else { return }
        transferID = nil
        runner.cancel()
        self.runner = nil
        finishUI()
        setStatus("已取消传输")
    }

    private func finishUI() {
        progress.stopAnimation(nil)
        startButton.isEnabled = true
        cancelButton.isEnabled = false
    }

    private func appendOutbound(_ data: Data) {
        let text = data.map { String(format: "%02x", $0) }.joined(separator: " ")
        outboundView.textStorage?.append(NSAttributedString(string: text + "\n", attributes: [
            .font: MXTheme.terminalFont, .foregroundColor: MXTheme.palette.cyan
        ]))
        if let storage = outboundView.textStorage, storage.length > 16_384 {
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length - 16_384))
        }
        outboundView.scrollToEndOfDocument(nil)
    }

    @objc private func feedHex() {
        let cleaned = hexField.stringValue.filter { !$0.isWhitespace }
        guard !cleaned.isEmpty else { return }
        guard cleaned.count % 2 == 0, let handler = handlerBox.get() else {
            setStatus(MXLongTailActionError.invalidHex.localizedDescription)
            return
        }
        var bytes: [UInt8] = []
        var cursor = cleaned.startIndex
        while cursor < cleaned.endIndex {
            let next = cleaned.index(cursor, offsetBy: 2, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
            guard let byte = UInt8(cleaned[cursor..<next], radix: 16) else {
                setStatus(MXLongTailActionError.invalidHex.localizedDescription)
                return
            }
            bytes.append(byte)
            cursor = next
        }
        hexField.stringValue = ""
        handler(Data(bytes))
    }

    public override func panelWillClose() {
        cancelTransfer()
        // 关闭面板/窗口即撤销该窗格尚未消费的授权，避免旧选择在后台继续可用。
        if let paneID = targetPaneID { sendStore.revoke(paneID: paneID) }
    }
}

// MARK: - VNC 视图控制器

/// 将 AppKit 滚动增量累积为 VNC 滚轮步数。AppKit 已按系统“自然滚动”偏好反转 scrollingDelta：
/// 正 scrollingDeltaY 表示向上滚动（按钮 4），正 scrollingDeltaX 表示向左滚动（按钮 6）。
/// 返回值 dx/dy 采用 VNCClient.sendWheel 语义：dx>0 向右（按钮 7），dy>0 向上（按钮 4）。
struct MXVNCScrollAccumulator {
    static let preciseStepThreshold: CGFloat = 24
    static let discreteStepThreshold: CGFloat = 1
    static let maxStepsPerEvent = 8

    private var accumulatorX: CGFloat = 0
    private var accumulatorY: CGFloat = 0

    mutating func reset() {
        accumulatorX = 0
        accumulatorY = 0
    }

    mutating func consume(scrollingDeltaX: CGFloat, scrollingDeltaY: CGFloat,
                          hasPreciseDeltas: Bool) -> (dx: Int, dy: Int) {
        let deltaX = scrollingDeltaX.isFinite ? scrollingDeltaX : 0
        let deltaY = scrollingDeltaY.isFinite ? scrollingDeltaY : 0
        let threshold = hasPreciseDeltas ? Self.preciseStepThreshold : Self.discreteStepThreshold
        accumulatorX += deltaX
        accumulatorY += deltaY
        let horizontalSteps = Int(accumulatorX / threshold)
        let verticalSteps = Int(accumulatorY / threshold)
        accumulatorX -= CGFloat(horizontalSteps) * threshold
        accumulatorY -= CGFloat(verticalSteps) * threshold
        let dx = max(-Self.maxStepsPerEvent, min(Self.maxStepsPerEvent, -horizontalSteps))
        let dy = max(-Self.maxStepsPerEvent, min(Self.maxStepsPerEvent, verticalSteps))
        return (dx, dy)
    }
}

final class MXVNCFrameView: NSView {
    var image: CGImage?
    var onPointer: ((Int, Int, UInt8, Bool) -> Void)?
    var onWheel: ((Int, Int) -> Void)?
    var onKey: ((UInt32, Bool) -> Void)?
    var onModifiers: ((UInt32, Bool) -> Void)?
    private var scrollAccumulator = MXVNCScrollAccumulator()

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private func imageRect() -> NSRect? {
        guard let image, image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let size = NSSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        MXTheme.palette.terminal.setFill()
        dirtyRect.fill()
        guard let image, let rect = imageRect() else { return }
        let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        // 视图是翻转坐标系（左上原点），必须让 NSImage 遵循翻转，否则远端帧会上下颠倒、指针 y 坐标也对不上。
        nsImage.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func framePoint(for event: NSEvent) -> (Int, Int)? {
        guard let image, let rect = imageRect() else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let scale = rect.width / CGFloat(image.width)
        let x = Int((point.x - rect.minX) / scale)
        let y = Int((point.y - rect.minY) / scale)
        return (max(0, min(image.width - 1, x)), max(0, min(image.height - 1, y)))
    }

    private func sendPointer(_ event: NSEvent, buttons: UInt8) {
        guard let (x, y) = framePoint(for: event) else { return }
        let moving = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(event.type)
        onPointer?(x, y, buttons, moving)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendPointer(event, buttons: 1)
    }
    override func mouseUp(with event: NSEvent) { sendPointer(event, buttons: 0) }
    override func mouseMoved(with event: NSEvent) { sendPointer(event, buttons: 0) }
    override func mouseDragged(with event: NSEvent) { sendPointer(event, buttons: 1) }
    override func rightMouseDown(with event: NSEvent) { sendPointer(event, buttons: 4) }
    override func rightMouseUp(with event: NSEvent) { sendPointer(event, buttons: 0) }
    override func rightMouseDragged(with event: NSEvent) { sendPointer(event, buttons: 4) }
    override func otherMouseDown(with event: NSEvent) { sendPointer(event, buttons: 2) }
    override func otherMouseUp(with event: NSEvent) { sendPointer(event, buttons: 0) }
    override func otherMouseDragged(with event: NSEvent) { sendPointer(event, buttons: 2) }

    override func scrollWheel(with event: NSEvent) {
        if event.phase == .began || event.phase == .cancelled { scrollAccumulator.reset() }
        guard let (x, y) = framePoint(for: event) else { return }
        // 滚轮事件同样更新远端指针位置，随后 sendWheel 在该坐标发送按下/释放对。
        onPointer?(x, y, 0, false)
        let steps = scrollAccumulator.consume(scrollingDeltaX: event.scrollingDeltaX,
                                              scrollingDeltaY: event.scrollingDeltaY,
                                              hasPreciseDeltas: event.hasPreciseScrollingDeltas)
        if steps.dx != 0 || steps.dy != 0 { onWheel?(steps.dx, steps.dy) }
        if event.phase == .ended || event.phase == .cancelled { scrollAccumulator.reset() }
    }

    func keysym(for event: NSEvent) -> UInt32? {
        switch event.keyCode {
        case 36: return 0xff0d          // Return
        case 48: return 0xff09          // Tab
        case 51: return 0xff08          // BackSpace
        case 53: return 0xff1b          // Escape
        case 117: return 0xffff         // Delete
        case 115: return 0xff50         // Home
        case 119: return 0xff57         // End
        case 116: return 0xff55         // PageUp
        case 121: return 0xff56         // PageDown
        case 123: return 0xff51         // Left
        case 124: return 0xff53         // Right
        case 125: return 0xff54         // Down
        case 126: return 0xff52         // Up
        case 122: return 0xffbe         // F1
        case 120: return 0xffbf         // F2
        case 99: return 0xffc0          // F3
        case 118: return 0xffc1         // F4
        case 96: return 0xffc2          // F5
        case 97: return 0xffc3          // F6
        case 98: return 0xffc4          // F7
        case 100: return 0xffc5         // F8
        case 101: return 0xffc6         // F9
        case 109: return 0xffc7         // F10
        case 103: return 0xffc8         // F11
        case 111: return 0xffc9         // F12
        default: break
        }
        if let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first, (0x20...0x7e).contains(scalar.value) {
            return UInt32(scalar.value)
        }
        return nil
    }

    private func activeModifiers(_ flags: NSEvent.ModifierFlags) -> [UInt32] {
        var keys: [UInt32] = []
        if flags.contains(.shift) { keys.append(0xffe1) }
        if flags.contains(.control) { keys.append(0xffe3) }
        if flags.contains(.option) { keys.append(0xffe9) }
        if flags.contains(.command) { keys.append(0xffeb) }
        return keys
    }

    override func keyDown(with event: NSEvent) {
        guard let keysym = keysym(for: event) else { return }
        let modifiers = activeModifiers(event.modifierFlags)
        for key in modifiers { onModifiers?(key, true) }
        onKey?(keysym, true)
        onKey?(keysym, false)
        for key in modifiers.reversed() { onModifiers?(key, false) }
    }

    override func keyUp(with event: NSEvent) {}

    override func flagsChanged(with event: NSEvent) {
        let pressed = activeModifiers(event.modifierFlags)
        let all: [UInt32] = [0xffe1, 0xffe3, 0xffe9, 0xffeb]
        for key in all { onModifiers?(key, pressed.contains(key)) }
    }
}

/// VNCClient 内部以 NSLock 同步，但未标注 Sendable；装箱以明确串行 worker 的跨线程使用。
private final class MXVNCClientBox: @unchecked Sendable {
    let client: VNCClient
    init(_ client: VNCClient) { self.client = client }
}

final class MXVNCInputQueue: @unchecked Sendable {
    enum Event: Sendable, Equatable {
        case pointer(Int, Int, UInt8, moving: Bool)
        case key(UInt32, Bool)
        case wheel(Int, Int)
    }

    private let worker = DispatchQueue(label: "MacXterm.VNC.input", qos: .userInitiated)
    private let send: @Sendable (Event) -> Void
    private let lock = NSLock()
    private var pending: [Event] = []
    private var stopped = false

    init(send: @escaping @Sendable (Event) -> Void) { self.send = send }

    var isStopped: Bool { lock.withLock { stopped } }

    func stop() {
        lock.withLock {
            stopped = true
            pending.removeAll()
        }
    }

    func enqueue(_ event: Event) {
        lock.withLock {
            guard !stopped else { return }
            if case .pointer(_, _, let buttons, true) = event,
               case .pointer(_, _, buttons, true)? = pending.last {
                pending[pending.count - 1] = event
                return
            }
            pending.append(event)
            guard pending.count == 1 else { return }
            worker.async { [self] in
                let batch = lock.withLock {
                    defer { pending = [] }
                    return pending
                }
                for item in batch {
                    guard !isStopped else { return }
                    send(item)
                }
            }
        }
    }
}

@MainActor
public final class MXVNCViewController: NSViewController {
    private let clientBox: MXVNCClientBox
    private var client: VNCClient { clientBox.client }
    private var ownsClient = false
    private let frameView = MXVNCFrameView()
    private let statusLabel = mxLabel("正在连接…", size: 11, color: MXTheme.palette.secondary)
    private let workQueue = DispatchQueue(label: "MacXterm.VNC.frame", qos: .userInitiated)
    private lazy var input: MXVNCInputQueue = MXVNCInputQueue { [weak self, clientBox] event in
        do {
            switch event {
            case let .pointer(x, y, buttons, _): try clientBox.client.sendPointer(x: x, y: y, buttons: buttons)
            case let .key(keysym, down): try clientBox.client.sendKey(keysym, down: down)
            case let .wheel(dx, dy): try clientBox.client.sendWheel(dx: dx, dy: dy)
            }
        } catch {
            let message = "VNC 输入发送失败：\(error.localizedDescription)"
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.input.isStopped else { return }
                self.setStatus(message)
            }
        }
    }
    private var started = false

    public init(client: VNCClient) {
        self.clientBox = MXVNCClientBox(client)
        super.init(nibName: nil, bundle: nil)
    }

    public convenience init(session: Session, credentials: CredentialStore = KeychainCredentialStore(),
                            trustedRootDER: Data? = nil) throws {
        guard session.kind == .vnc else { throw DesktopError.unsupportedProtocol }
        let port: UInt16 = session.conn.port == 0 ? 5900 : session.conn.port
        let record = (try? session.rawBookmark.flatMap { try BookmarkRecord.decode($0).get() })
            ?? BookmarkTemplate.record(for: .vnc, host: session.conn.host, port: port, user: nil)
        guard var record else { throw DesktopError.invalidBookmark }
        record.retarget(host: session.conn.host, port: port, user: nil)
        let endpoint = try DesktopEndpoint(bookmark: record)
        // VNCClient 的加密构造要求 TLS 从 RFB 字节零开始，密码只经回调按需从钥匙串读取。
        let client = try VNCClient(endpoint: endpoint, trustedRootDER: trustedRootDER) {
            guard let password = try credentials.secret(kind: .password, forSession: session.path.key) else {
                throw DesktopError.authenticationRequired
            }
            return password
        }
        self.init(client: client)
        self.ownsClient = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override public func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 640))
        container.wantsLayer = true
        container.layer?.backgroundColor = MXTheme.palette.main.cgColor
        frameView.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(frameView)
        container.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            frameView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            frameView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            frameView.topAnchor.constraint(equalTo: container.topAnchor),
            frameView.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -4),
            statusLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            statusLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            statusLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
        ])
        view = container
        frameView.onPointer = { [input] x, y, buttons, moving in
            input.enqueue(.pointer(x, y, buttons, moving: moving))
        }
        frameView.onKey = { [input] in input.enqueue(.key($0, $1)) }
        frameView.onModifiers = frameView.onKey
        frameView.onWheel = { [input] in input.enqueue(.wheel($0, $1)) }
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        statusLabel.stringValue = "正在连接 VNC 服务器…（支持 Tight/ZRLE/Hextile/CopyRect/Raw 与滚轮）"
        start()
    }

    override public func viewWillDisappear() {
        super.viewWillDisappear()
        stop()
    }

    public func start() {
        guard !started else { return }
        started = true
        // VNCClient 要求 connect/nextFrame 串行在同一 worker；输入与 close 可在其它队列。
        let clientBox = self.clientBox
        let input = self.input
        workQueue.async { [weak self] in
            guard let self else { return }
            do {
                let name = try clientBox.client.connect()
                DispatchQueue.main.async {
                    self.setStatus("已连接 \(name) · 支持 Tight/ZRLE/Hextile/CopyRect/Raw 与滚轮")
                }
                while true {
                    let frame = try clientBox.client.nextFrame()
                    if input.isStopped { return }
                    guard let image = frame.image else { continue }
                    DispatchQueue.main.async { self.frameView.image = image; self.frameView.needsDisplay = true }
                }
            } catch {
                input.stop()
                DispatchQueue.main.async { self.setStatus("VNC 结束：\(error.localizedDescription)") }
            }
        }
    }

    public func stop() {
        input.stop()
        // 外部注入的 VNCClient 生命周期归调用方；停止显示时不擅自关闭其连接。
        if ownsClient { client.close() }
    }

    private func setStatus(_ text: String) {
        statusLabel.stringValue = text
    }

    deinit {
        if ownsClient { clientBox.client.close() }
    }
}

private final class MXVNCWindowController: NSWindowController, NSWindowDelegate {
    private static var retained: [ObjectIdentifier: MXVNCWindowController] = [:]

    init(vc: MXVNCViewController, from window: NSWindow?) {
        let size = NSSize(width: 900, height: 680)
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.title = "VNC 远程桌面"
        win.minSize = NSSize(width: 480, height: 380)
        win.contentViewController = vc
        super.init(window: win)
        win.delegate = self
        if let parent = window {
            win.setFrameOrigin(NSPoint(x: parent.frame.midX - size.width / 2,
                                       y: parent.frame.midY - size.height / 2))
        } else {
            win.center()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func present(from window: NSWindow?) {
        Self.retained[ObjectIdentifier(self)] = self
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        (contentViewController as? MXVNCViewController)?.stop()
        Self.retained.removeValue(forKey: ObjectIdentifier(self))
    }
}

// MARK: - 统一门面

@MainActor
public final class MXLongTailActions {
    public init() {}

    @discardableResult
    public func showMacro(from window: NSWindow?, manager: TabManager? = nil,
                          paneID: UUID? = nil, writer: ((String) -> Bool)? = nil) -> MXMacroPanelController {
        let controller = MXMacroPanelController(from: window, manager: manager, paneID: paneID, writer: writer)
        controller.present(from: window)
        return controller
    }

    @discardableResult
    public func showMultiExec(from window: NSWindow?, targets: [UUID],
                              writer: @escaping (String, UUID) -> Bool) -> MXMultiExecPanelController {
        let controller = MXMultiExecPanelController(from: window, targets: targets, writer: writer)
        controller.present(from: window)
        return controller
    }

    @discardableResult
    public func showForwarding(from window: NSWindow?) -> MXForwardingPanelController {
        let controller = MXForwardingPanelController(from: window)
        controller.present(from: window)
        return controller
    }

    @discardableResult
    public func showSerial(from window: NSWindow?) -> MXSerialPanelController {
        let controller = MXSerialPanelController(from: window)
        controller.present(from: window)
        return controller
    }

    @discardableResult
    public func showZModem(from window: NSWindow?,
                           transport: MXZModemTransport? = nil,
                           targetPaneID: UUID? = nil,
                           targetDestination: String = "本地终端") -> MXZModemPanelController {
        let controller = MXZModemPanelController(from: window, transport: transport)
        controller.targetPaneID = targetPaneID
        controller.targetDestination = targetDestination
        controller.present(from: window)
        return controller
    }

    @discardableResult
    public func showVNC(from window: NSWindow?, session: Session? = nil,
                        credentials: CredentialStore? = nil) -> MXVNCViewController? {
        guard let session else {
            showAlert("请从 VNC 会话打开远程桌面")
            return nil
        }
        do {
            let vc = try MXVNCViewController(session: session,
                                             credentials: credentials ?? KeychainCredentialStore())
            MXVNCWindowController(vc: vc, from: window).present(from: window)
            return vc
        } catch {
            showAlert("VNC 启动失败：\(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    public func showVNC(from window: NSWindow?, client: VNCClient) -> MXVNCViewController {
        let vc = MXVNCViewController(client: client)
        MXVNCWindowController(vc: vc, from: window).present(from: window)
        return vc
    }

    private func showAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
