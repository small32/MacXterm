import AppKit

public final class MXTerminalView: NSView {
    public let paneID: UUID
    public static let zModemStatusDidChange = Notification.Name("MXTerminalView.zModemStatusDidChange")
    public let screen = TermScreen(cols: 120, rows: 32)
    public var onInput: ((Data) -> Void)?
    public var onResize: ((UInt16, UInt16) -> Void)?
    public var onZModemStatus: ((String) -> Void)?
    public private(set) var selectedText: String = ""
    public private(set) var zModemStatusText: String?
    public private(set) var zModemLastReceivedFiles: [URL] = []
    public var isZModemTransferActive: Bool { activeZModem != nil }
    var zModemConfiguration = ZModemAutoConfiguration()
    private struct ActiveZModem {
        let id: UInt64
        let direction: ZModemDirection
        let session: ZModemAutoSession
    }
    private var activeZModem: ActiveZModem?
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
    deinit { activeZModem?.session.cancel() }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }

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
        for event in zModemRouter.consume(data) {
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

    private func renderTerminal(_ data: Data) {
        // 输出可能滚屏，旧的行号锚点会指向错误内容，直接失效选区。
        clearSelection()
        screen.feed(data)
        needsDisplay = true
    }

    private func beginZModem(direction: ZModemDirection, data: Data) {
        nextZModemID &+= 1
        let id = nextZModemID
        let session = ZModemAutoSession(
            direction: direction,
            configuration: zModemConfiguration,
            onOutput: { [weak self] bytes in self?.forwardZModemOutput(bytes, id: id) },
            onCompletion: { [weak self] outcome in self?.finishZModem(outcome, id: id) }
        )
        activeZModem = ActiveZModem(id: id, direction: direction, session: session)
        zModemLastReceivedFiles = []
        updateZModemStatus(direction == .receive ? "ZModem 正在接收…" : "ZModem 正在发送…")
        session.enqueueFromPeer(data)
        session.start()
    }

    /// readForPeer 产出的协议数据仍经上层注入的远端写回闭包发送。
    private func forwardZModemOutput(_ data: Data, id: UInt64) {
        guard activeZModem?.id == id else { return }
        onInput?(data)
    }

    private func finishZModem(_ outcome: ZModemAutoOutcome, id: UInt64) {
        guard let active = activeZModem, active.id == id else { return }
        activeZModem = nil
        zModemRouter.reset()
        let status: String
        switch outcome {
        case .completed(let files):
            if active.direction == .receive {
                zModemLastReceivedFiles = files
                status = "ZModem 传输完成：\(files.count) 个文件"
            } else {
                zModemLastReceivedFiles = []
                status = "ZModem 发送完成"
            }
        case .cancelled(let reason):
            status = reason.map { "ZModem 已取消：\($0)" } ?? "ZModem 传输已取消"
        case .failed(let reason):
            status = "ZModem 传输失败：\(reason)"
        }
        updateZModemStatus(status)
    }

    private func updateZModemStatus(_ text: String) {
        zModemStatusText = text
        needsDisplay = true
        onZModemStatus?(text)
        NotificationCenter.default.post(name: Self.zModemStatusDidChange, object: self, userInfo: ["status": text])
    }

    public func clearZModemStatus() {
        guard activeZModem == nil, zModemStatusText != nil else { return }
        zModemStatusText = nil
        needsDisplay = true
    }

    /// 取消当前自动传输并退出接管；后续远端字节立即恢复终端渲染。
    public func cancelZModemTransfer() {
        guard let active = activeZModem else { return }
        activeZModem = nil
        zModemRouter.reset()
        onInput?(ZModemAutoSession.abortSequence)
        active.session.cancel()
        updateZModemStatus("ZModem 传输已取消")
    }

    private func abortZModemForTeardown() {
        guard let active = activeZModem else { return }
        activeZModem = nil
        zModemRouter.reset()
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
                let fg = color(for: cell.fgColor, fallbackIndex: cell.fg)
                let bg = color(for: cell.bgColor, fallbackIndex: cell.bg)
                let isSelected = selectedCols?.contains(col) ?? false
                if !isSelected && (cell.bgColor != .default || cell.bg != 16) {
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
        if let status = zModemStatusText, !status.isEmpty {
            drawZModemBanner(status)
        }
    }

    private func drawZModemBanner(_ text: String) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: MXTheme.font(size: 11, weight: .medium),
            .foregroundColor: MXPalette.dark.brightText
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let width = min(max(0, bounds.width - 16), textSize.width + 20)
        guard width > 20 else { return }
        let banner = NSRect(x: max(8, bounds.width - width - 8), y: 6, width: width, height: 22)
        NSColor.black.withAlphaComponent(0.84).setFill()
        NSBezierPath(roundedRect: banner, xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(with: NSRect(x: banner.minX + 10, y: banner.minY + 5,
                                             width: banner.width - 20, height: textSize.height),
                                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: attributes, context: nil)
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

    public override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v":
                clearSelection()
                if let text = NSPasteboard.general.string(forType: .string) {
                    sendUserInput(Data(text.utf8))
                }
                return
            case "c":
                if !selectedText.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(selectedText, forType: .string)
                }
                return
            default:
                break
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
        if let encoded = screen.encodeMouseEvent(TermMouseEvent(kind: .press, button: .left, col: position.col, row: position.row)) {
            sendUserInput(Data(encoded.utf8))
            return
        }
        guard event.buttonNumber == 0 else { return }
        selectionAnchor = position
        selectionHead = position
        updateSelectedText()
    }

    public override func mouseDragged(with event: NSEvent) {
        let position = cellPosition(from: convert(event.locationInWindow, from: nil))
        if let encoded = screen.encodeMouseEvent(TermMouseEvent(kind: .move, button: .left, col: position.col, row: position.row)) {
            sendUserInput(Data(encoded.utf8))
            return
        }
        guard selectionAnchor != nil else { return }
        selectionHead = position
        updateSelectedText()
    }

    public override func mouseUp(with event: NSEvent) {
        let position = cellPosition(from: convert(event.locationInWindow, from: nil))
        if let encoded = screen.encodeMouseEvent(TermMouseEvent(kind: .release, button: .left, col: position.col, row: position.row)) {
            sendUserInput(Data(encoded.utf8))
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
        let encoded = screen.encodeMouseEvent(TermMouseEvent(
            kind: event.deltaY > 0 ? .wheelUp : .wheelDown, button: .none,
            col: screen.cursorX, row: screen.cursorY))
        if let encoded { sendUserInput(Data(encoded.utf8)) }
    }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                  green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}
