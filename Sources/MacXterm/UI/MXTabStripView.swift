import AppKit

public final class MXTabStripView: NSView {
    public var onShowHome: (() -> Void)?
    public var onNewTerminal: (() -> Void)?
    public var onQuickConnect: ((String) -> Void)?
    public var onSelectTab: ((UUID) -> Void)?
    public var onCloseTab: ((UUID) -> Void)?

    public struct TabItem {
        public let id: UUID
        public let title: String
        public let isHome: Bool
    }

    private let quickField = NSTextField()
    private let homeButton = NSButton()
    private let plusButton = NSButton()
    private let overflow = NSPopUpButton(frame: .zero, pullsDown: true)
    private var tabs: [TabItem] = []
    private var activeID: UUID?
    private var tabButtons: [NSButton] = []
    private var closeButtons: [NSButton] = []
    private let tabWidth: CGFloat = 160
    private let closeButtonWidth: CGFloat = 20

    public override var isFlipped: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func setup() {
        let p = MXTheme.palette
        wantsLayer = true
        layer?.backgroundColor = p.panel.cgColor
        quickField.placeholderString = "快速连接 user@host"
        quickField.font = MXTheme.font(size: 11)
        quickField.isBezeled = false
        quickField.drawsBackground = false
        quickField.focusRingType = .none
        quickField.target = self
        quickField.action = #selector(quickConnect)
        quickField.frame = NSRect(x: 8, y: 3, width: 224, height: 18)
        addSubview(quickField)

        homeButton.title = ""
        homeButton.bezelStyle = .inline
        homeButton.isBordered = false
        homeButton.image = MXAssets.image("hometab")
        homeButton.imagePosition = .imageOnly
        homeButton.toolTip = "主页"
        homeButton.target = self
        homeButton.action = #selector(showHome)
        homeButton.frame = NSRect(x: 244, y: 1, width: 57, height: 22)
        addSubview(homeButton)

        plusButton.title = ""
        plusButton.bezelStyle = .inline
        plusButton.isBordered = false
        plusButton.image = MXAssets.image("plusbtn")
        plusButton.imagePosition = .imageOnly
        plusButton.toolTip = "新建终端"
        plusButton.target = self
        plusButton.action = #selector(newTerminal)
        plusButton.frame = NSRect(x: 306, y: 1, width: 34, height: 23)
        addSubview(plusButton)
        overflow.isHidden = true
        overflow.isBordered = false
        overflow.toolTip = "其他标签"
        addSubview(overflow)
    }

    public override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize.width != frame.width
        super.setFrameSize(newSize)
        if changed { render(tabs: tabs, activeID: activeID) }
    }

    public func render(tabs: [TabItem], activeID: UUID?) {
        self.tabs = tabs
        self.activeID = activeID
        for button in tabButtons + closeButtons { button.removeFromSuperview() }
        tabButtons = []
        closeButtons = []
        let p = MXTheme.palette
        let startX: CGFloat = 306
        let plusWidth: CGFloat = 34
        let gap: CGFloat = 4
        let available = max(80, bounds.width - startX - plusWidth - 8)
        let count = max(1, tabs.count)
        var width = min(tabWidth, floor((available - CGFloat(count - 1) * gap) / CGFloat(count)))
        let minTabWidth: CGFloat = 96
        let overflowWidth: CGFloat = 42
        let visibleCount = width >= minTabWidth ? tabs.count : max(1, Int((available - overflowWidth + gap) / (minTabWidth + gap)))
        if width < minTabWidth { width = minTabWidth }
        var visibleIndices = Array(0..<min(visibleCount, tabs.count))
        if let activeIndex = tabs.firstIndex(where: { $0.id == activeID }),
           activeIndex >= visibleCount, !visibleIndices.isEmpty {
            // 标签过多时仍保留活动标签的位置，避免用户看不到当前所在标签。
            visibleIndices[visibleIndices.count - 1] = activeIndex
        }
        var x = startX
        for index in visibleIndices {
            let item = tabs[index]
            let isActive = item.id == activeID
            let background = isActive ? (item.isHome ? p.activeTabHome : p.activeTabTerm) : p.inactiveTab
            let foreground = tabTextColor(background: background, isActive: isActive, palette: p)

            let button = NSButton(title: "", target: self, action: #selector(selectTab(_:)))
            button.tag = index
            button.bezelStyle = .inline
            button.isBordered = false
            button.font = MXTheme.font(size: 11)
            button.wantsLayer = true
            button.layer?.backgroundColor = background.cgColor
            button.attributedTitle = styledTitle(item.title, color: foreground, size: 11)
            button.frame = NSRect(x: x, y: 1, width: width - closeButtonWidth - 2, height: 22)
            addSubview(button)
            tabButtons.append(button)

            let close = NSButton(title: "", target: self, action: #selector(closeTab(_:)))
            close.tag = index
            close.bezelStyle = .inline
            close.isBordered = false
            close.font = MXTheme.font(size: 13, weight: .medium)
            close.toolTip = "关闭标签"
            close.wantsLayer = true
            close.layer?.backgroundColor = background.cgColor
            close.attributedTitle = styledTitle("×", color: foreground, size: 13)
            close.frame = NSRect(x: x + width - closeButtonWidth, y: 1, width: closeButtonWidth, height: 22)
            addSubview(close)
            closeButtons.append(close)

            x += width + gap
        }
        // 加号始终留在窗口内，窄窗口时标签收缩，不会把 × 挤出可视区域。
        plusButton.frame = NSRect(x: min(max(x + gap, startX), bounds.width - plusWidth - 6), y: 1, width: plusWidth, height: 23)
        overflow.removeAllItems()
        overflow.isHidden = visibleIndices.count == tabs.count
        if !overflow.isHidden {
            overflow.frame = NSRect(x: bounds.width - overflowWidth, y: 1, width: overflowWidth, height: 22)
            overflow.addItem(withTitle: "…")
            let visible = Set(visibleIndices)
            for (index, tab) in tabs.enumerated() where !visible.contains(index) {
                let item = NSMenuItem(title: "\(index + 1). \(tab.title)", action: #selector(selectHidden(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = tab.id
                overflow.menu?.addItem(item)
            }
        }
        needsDisplay = true
    }

    private func styledTitle(_ text: String, color: NSColor, size: CGFloat) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: MXTheme.font(size: size),
            .foregroundColor: color
        ])
    }

    private func tabTextColor(background: NSColor, isActive: Bool, palette p: MXPalette) -> NSColor {
        guard isActive else { return p.secondary }
        let rgb = background.usingColorSpace(.deviceRGB) ?? background
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        rgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        // 浅色主题的活动终端标签用深色背景，按亮度选字色才能保持可读。
        return 0.2126 * r + 0.7152 * g + 0.0722 * b > 0.5 ? MXPalette.light.mainText : MXPalette.dark.brightText
    }

    public override func draw(_ dirtyRect: NSRect) {
        let p = MXTheme.palette
        p.panel.setFill()
        dirtyRect.fill()
        p.border.setStroke()
        let line = NSBezierPath()
        line.move(to: NSPoint(x: 0, y: bounds.height - 0.5))
        line.line(to: NSPoint(x: bounds.width, y: bounds.height - 0.5))
        line.stroke()
        p.border.setStroke()
        NSBezierPath(rect: NSRect(x: 1, y: 2, width: 238, height: 20)).stroke()
    }

    public func applyTheme() {
        let p = MXTheme.palette
        layer?.backgroundColor = p.panel.cgColor
        quickField.textColor = p.mainText
        homeButton.contentTintColor = p.treeText
        plusButton.contentTintColor = p.treeText
        for (position, button) in tabButtons.enumerated() {
            let index = button.tag
            guard tabs.indices.contains(index), position < closeButtons.count else { continue }
            let item = tabs[index]
            let isActive = item.id == activeID
            let background = isActive ? (item.isHome ? p.activeTabHome : p.activeTabTerm) : p.inactiveTab
            let foreground = tabTextColor(background: background, isActive: isActive, palette: p)
            button.layer?.backgroundColor = background.cgColor
            button.attributedTitle = styledTitle(item.title, color: foreground, size: 11)
            let close = closeButtons[position]
            close.layer?.backgroundColor = background.cgColor
            close.attributedTitle = styledTitle("×", color: foreground, size: 13)
        }
        needsDisplay = true
    }

    public func focusQuickField() { window?.makeFirstResponder(quickField) }

    @objc private func showHome() { onShowHome?() }
    @objc private func selectHidden(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { onSelectTab?(id) }
    }
    @objc private func newTerminal() { onNewTerminal?() }
    @objc private func quickConnect() {
        let value = quickField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        quickField.stringValue = ""
        onQuickConnect?(value)
    }
    @objc private func selectTab(_ sender: NSButton) {
        guard tabs.indices.contains(sender.tag) else { return }
        onSelectTab?(tabs[sender.tag].id)
    }
    @objc private func closeTab(_ sender: NSButton) {
        guard tabs.indices.contains(sender.tag) else { return }
        onCloseTab?(tabs[sender.tag].id)
    }
}
