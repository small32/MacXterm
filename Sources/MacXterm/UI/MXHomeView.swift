import AppKit

public final class MXHomeView: NSView {
    public var onNewTerminal: (() -> Void)?
    public var onQuickConnect: (() -> Void)?
    public var onOpenSession: ((Session) -> Void)?
    public var onSearch: ((String) -> Void)?

    private let searchField = NSSearchField()
    private let recentGrid = NSView()
    private var recentSessions: [Session] = []
    private var logo = NSTextField()
    private var subtitle = NSTextField()
    private var recentTitle = NSTextField()
    private var buttons: [NSButton] = []

    public override var isFlipped: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func setup() {
        let p = MXTheme.palette
        wantsLayer = true
        layer?.backgroundColor = p.main.cgColor

        logo = NSTextField(labelWithString: "MacXterm")
        logo.font = NSFont.systemFont(ofSize: 40, weight: .bold)
        logo.textColor = p.titleText
        logo.alignment = .center
        logo.translatesAutoresizingMaskIntoConstraints = false
        addSubview(logo)

        subtitle = NSTextField(labelWithString: "macOS 原生终端 · 会话与远程桌面")
        subtitle.font = MXTheme.font(size: 12)
        subtitle.textColor = p.secondary
        subtitle.alignment = .center
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subtitle)

        let newTerminal = makeButton("新建本地终端")
        newTerminal.target = self
        newTerminal.action = #selector(newTerminalClicked)
        let quickConnect = makeButton("快速连接 / 导入会话")
        quickConnect.target = self
        quickConnect.action = #selector(quickConnectClicked)
        self.buttons = [newTerminal, quickConnect]
        let buttonStack = NSStackView(views: [newTerminal, quickConnect])
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 90
        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(buttonStack)

        searchField.placeholderString = "搜索会话"
        searchField.font = MXTheme.font(size: 12)
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.wantsLayer = true
        searchField.layer?.borderColor = p.searchBorder.cgColor
        searchField.layer?.borderWidth = 1
        searchField.layer?.cornerRadius = 2
        searchField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(searchField)

        recentTitle = NSTextField(labelWithString: "最近的会话")
        recentTitle.font = MXTheme.font(size: 12, weight: .medium)
        recentTitle.textColor = p.mainText
        recentTitle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(recentTitle)

        recentGrid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(recentGrid)

        NSLayoutConstraint.activate([
            logo.centerXAnchor.constraint(equalTo: centerXAnchor),
            logo.bottomAnchor.constraint(equalTo: centerYAnchor, constant: -68),
            subtitle.centerXAnchor.constraint(equalTo: centerXAnchor),
            subtitle.topAnchor.constraint(equalTo: logo.bottomAnchor, constant: 6),
            buttonStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            buttonStack.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 22),
            searchField.centerXAnchor.constraint(equalTo: centerXAnchor),
            searchField.widthAnchor.constraint(equalToConstant: MXMetrics.searchWidth),
            searchField.heightAnchor.constraint(equalToConstant: MXMetrics.searchHeight),
            searchField.topAnchor.constraint(equalTo: buttonStack.bottomAnchor, constant: 14),
            recentTitle.centerXAnchor.constraint(equalTo: centerXAnchor),
            recentTitle.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 34),
            recentGrid.centerXAnchor.constraint(equalTo: centerXAnchor),
            recentGrid.topAnchor.constraint(equalTo: recentTitle.bottomAnchor, constant: 10),
            recentGrid.widthAnchor.constraint(equalToConstant: 561)
        ])
    }

    private func makeButton(_ title: String) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.font = MXTheme.font(size: 12)
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: MXTheme.font(size: 12), .foregroundColor: MXTheme.palette.titleText
        ])
        button.wantsLayer = true
        button.layer?.backgroundColor = MXTheme.palette.buttonFill.cgColor
        button.layer?.borderColor = MXTheme.palette.buttonBorder.cgColor
        button.layer?.borderWidth = 1
        button.layer?.cornerRadius = 3
        button.setFrameSize(NSSize(width: 205, height: MXMetrics.homeButtonHeight))
        return button
    }

    public func applyTheme() {
        let p = MXTheme.palette
        layer?.backgroundColor = p.main.cgColor
        logo.textColor = p.titleText
        subtitle.textColor = p.secondary
        recentTitle.textColor = p.mainText
        searchField.layer?.borderColor = p.searchBorder.cgColor
        searchField.textColor = p.mainText
        for button in buttons {
            button.layer?.backgroundColor = p.buttonFill.cgColor
            button.layer?.borderColor = p.buttonBorder.cgColor
            button.attributedTitle = NSAttributedString(string: button.title, attributes: [
                .font: MXTheme.font(size: 12), .foregroundColor: p.titleText
            ])
        }
        reload(sessions: recentSessions)
    }

    public func reload(sessions: [Session]) {
        let p = MXTheme.palette
        recentSessions = Array(sessions.prefix(9))
        for sub in recentGrid.subviews { sub.removeFromSuperview() }
        let colWidth = 187
        for (index, session) in recentSessions.enumerated() {
            let col = index % 3
            let row = index / 3
            let button = NSButton(title: session.name, target: self, action: #selector(openRecent(_:)))
            button.tag = index
            button.bezelStyle = .inline
            button.isBordered = false
            button.alignment = .left
            button.font = MXTheme.font(size: 11)
            button.contentTintColor = p.blue
            button.frame = NSRect(x: col * colWidth, y: row * 24, width: colWidth, height: 22)
            recentGrid.addSubview(button)
        }
        recentGrid.frame = NSRect(x: 0, y: 0, width: 561, height: CGFloat(max(1, (recentSessions.count + 2) / 3)) * 24)
    }

    @objc private func newTerminalClicked() { onNewTerminal?() }
    @objc private func quickConnectClicked() { onQuickConnect?() }
    @objc private func searchChanged() { onSearch?(searchField.stringValue) }
    @objc private func openRecent(_ sender: NSButton) {
        guard recentSessions.indices.contains(sender.tag) else { return }
        onOpenSession?(recentSessions[sender.tag])
    }
}
