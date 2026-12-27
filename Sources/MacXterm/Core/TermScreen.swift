import Foundation

/// 终端颜色：默认色 / 256 色调色板 / 24 位真彩色。
public enum TermColor: Equatable, Hashable, Sendable {
    /// 终端默认前景/背景色。
    case `default`
    /// 256 色调色板索引（0..15 为 ANSI 基础色，16..231 为 6x6x6 立方，232..255 为灰度）。
    case palette(UInt8)
    /// 24 位 RGB。
    case rgb(UInt8, UInt8, UInt8)

    public var isDefault: Bool {
        if case .default = self { return true }
        return false
    }
}

/// 终端鼠标事件类型（用于把 UI 鼠标事件编码成 xterm 转义序列）。
public struct TermMouseEvent: Equatable, Hashable, Sendable {
    public enum Kind: Equatable, Hashable, Sendable {
        case press, release, move, wheelUp, wheelDown
    }
    public enum Button: Equatable, Hashable, Sendable {
        case left, middle, right, none
    }
    public var kind: Kind
    public var button: Button
    /// 0-based 列 / 行。
    public var col: Int
    public var row: Int
    public var shift: Bool = false
    public var meta: Bool = false
    public var control: Bool = false

    public init(kind: Kind, button: Button = .none, col: Int, row: Int,
                shift: Bool = false, meta: Bool = false, control: Bool = false) {
        self.kind = kind
        self.button = button
        self.col = col
        self.row = row
        self.shift = shift
        self.meta = meta
        self.control = control
    }
}

/// 终端屏幕模型 + VT/ANSI 解析器（供 PTY 输出渲染）。
/// 支持：换行/回车/退格/制表、CSI 光标移动/定位/清屏/清行、SGR 16/256/真彩色、
/// scrollback 滚动缓冲、备用屏（1049/1047/1048）、滚动区域（DECSTBM）、
/// DEC 鼠标模式（1000/1002/1003/1006/1015）与鼠标事件编码、OSC 52 剪贴板。
public final class TermScreen {
    public struct Cell: Equatable, Hashable {
        public var ch: Character = " "
        /// 0..15 基础调色板；16 = 默认（兼容旧字段）。完整颜色见 fgColor/bgColor。
        public var fg: UInt8 = 16
        public var bg: UInt8 = 16
        /// 完整颜色（256 色 / 真彩色）。`.default` 与 fg==16 对应。
        public var fgColor: TermColor = .default
        public var bgColor: TermColor = .default
        public var bold: Bool = false
        public var underline: Bool = false
        public var reverse: Bool = false
        /// 该字符占用的终端列数（1 或 2）；宽字符的后续列用 `isWideContinuation` 占位。
        public var displayWidth: Int = 1
        public var isWideContinuation: Bool = false

        public init() {}
        public init(ch: Character, fg: UInt8 = 16, bg: UInt8 = 16) {
            self.ch = ch
            self.fg = fg
            self.bg = bg
            if fg != 16 { self.fgColor = .palette(fg) }
            if bg != 16 { self.bgColor = .palette(bg) }
            self.displayWidth = Self.measureDisplayWidth(ch)
        }
        public init(ch: Character, fg: UInt8, bg: UInt8,
                    fgColor: TermColor, bgColor: TermColor,
                    bold: Bool = false, underline: Bool = false, reverse: Bool = false) {
            self.ch = ch
            self.fg = fg
            self.bg = bg
            self.fgColor = fgColor
            self.bgColor = bgColor
            self.bold = bold
            self.underline = underline
            self.reverse = reverse
            self.displayWidth = Self.measureDisplayWidth(ch)
        }

        /// 估算字符在等宽终端网格中的列宽：CJK 全角、emoji 与组合标记按终端常见规则处理。
        public static func measureDisplayWidth(_ ch: Character) -> Int {
            let scalars = ch.unicodeScalars
            guard let base = scalars.first else { return 0 }
            // 组合标记、变体选择符、孤立 ZWJ/keycap 组合符不占独立列，附在前一个字素上。
            if isCombining(base) || isVariationSelector(base) || base.value == 0x200D || base.value == 0x20E3 { return 0 }
            // 区域指示符成对构成国旗，占 2 列。
            if isRegionalIndicator(base) {
                var pairs = 0
                for scalar in scalars where isRegionalIndicator(scalar) { pairs += 1 }
                return pairs >= 2 ? 2 : 1
            }
            if isEmojiBase(base) {
                // ZWJ 序列、肤色修饰、keycap 等组合 emoji 整体计 2 列。
                if scalars.contains(where: { $0.value == 0x200D || isEmojiModifier($0) || isCombiningEnclosingKeycap($0) }) {
                    return 2
                }
                // 仅当后续没有 ZWJ/修饰符号时按单个字形宽度判断。
            }
            let hasEmojiPresentation = scalars.contains { isEmojiPresentation($0) }
            return isWideOrFullwidth(base) || hasEmojiPresentation ? 2 : 1
        }

        /// 判断 ch 是否是紧邻前一个字形时应合并的扩展部分（组合标记、VS、ZWJ、肤色、keycap、成对国旗）。
        static func isGraphemeExtender(_ ch: Character, previous: Character) -> Bool {
            guard let first = ch.unicodeScalars.first else { return false }
            // 前一字形以 ZWJ 结尾时，后续任何字符都属于同一个字素簇。
            if previous.unicodeScalars.last?.value == 0x200D { return true }
            if first.value == 0x200D { return true }
            if isVariationSelector(first) || isEmojiModifier(first) || isCombiningEnclosingKeycap(first) { return true }
            if isCombining(first) { return true }
            if (0xE0020...0xE007F).contains(first.value) { return true } // emoji tag 序列
            if isRegionalIndicator(first) {
                let prev = previous.unicodeScalars
                return prev.count == 1 && isRegionalIndicator(prev.first!)
            }
            return false
        }

        private static func isCombining(_ s: UnicodeScalar) -> Bool {
            let v = s.value
            return (0x0300...0x036F).contains(v) || (0x1AB0...0x1AFF).contains(v)
                || (0x1DC0...0x1DFF).contains(v) || (0x20D0...0x20FF).contains(v)
                || (0xFE20...0xFE2F).contains(v)
                || (0x1F3FB...0x1F3FF).contains(v) // emoji 肤色修饰
        }

        private static func isVariationSelector(_ s: UnicodeScalar) -> Bool {
            (0xFE00...0xFE0F).contains(s.value) || (0xE0100...0xE01EF).contains(s.value)
        }

        private static func isEmojiModifier(_ s: UnicodeScalar) -> Bool {
            (0x1F3FB...0x1F3FF).contains(s.value)
        }

        private static func isCombiningEnclosingKeycap(_ s: UnicodeScalar) -> Bool {
            s.value == 0x20E3
        }

        private static func isRegionalIndicator(_ s: UnicodeScalar) -> Bool {
            (0x1F1E6...0x1F1FF).contains(s.value)
        }

        /// Unicode Emoji_Presentation=Yes 的 BMP 码点；✓、✗、❤ 等默认文本呈现的符号不计宽，
        /// 只有带 VS16（0xFE0F）时才按 emoji 占两列。
        private static func isDefaultBMPEmoji(_ v: UInt32) -> Bool {
            switch v {
            case 0x231A...0x231B, 0x23E9...0x23EC, 0x23F0, 0x23F3, 0x23F8...0x23FA,
                 0x25FD...0x25FE, 0x2614...0x2615, 0x2648...0x2653, 0x267F,
                 0x2693, 0x26A1, 0x26AA...0x26AB, 0x26BD...0x26BE, 0x26C4...0x26C5,
                 0x26CE, 0x26D4, 0x26EA, 0x26F2...0x26F3, 0x26F5, 0x26FA, 0x26FD,
                 0x2705, 0x270A...0x270B, 0x2728, 0x274C, 0x274E, 0x2753...0x2755,
                 0x2757, 0x2795...0x2797, 0x27B0, 0x27BF:
                return true
            default:
                return false
            }
        }

        private static func isEmojiPresentation(_ s: UnicodeScalar) -> Bool {
            let v = s.value
            return (0x1F300...0x1FAFF).contains(v)
                || isDefaultBMPEmoji(v)
                || (0x1F000...0x1F2FF).contains(s.value)
                || s.value == 0x231A || s.value == 0x231B || (0x23E9...0x23F3).contains(v)
                || (0x23F8...0x23FA).contains(v) || s.value == 0x23CF
                || s.value == 0x24C2 || s.value == 0x25AA || s.value == 0x25AB
                || s.value == 0x25B6 || s.value == 0x25C0 || (0x25FB...0x25FE).contains(v)
                || s.value == 0x2934 || s.value == 0x2935 || (0x2B05...0x2B07).contains(v)
                || s.value == 0x2B1B || s.value == 0x2B1C || s.value == 0x2B50 || s.value == 0x2B55
                || s.value == 0x3030 || s.value == 0x303D || s.value == 0x3297 || s.value == 0x3299
                || (0xFE0F == s.value)
        }

        private static func isEmojiBase(_ s: UnicodeScalar) -> Bool {
            isEmojiPresentation(s) || (0x0023...0x0039).contains(s.value) || s.value == 0x00A9 || s.value == 0x00AE
        }

        private static func isWideOrFullwidth(_ s: UnicodeScalar) -> Bool {
            let v = s.value
            if (0x1100...0x115F).contains(v) || v == 0x2329 || v == 0x232A { return true }
            if (0x2E80...0x303E).contains(v) || (0x3040...0xA4CF).contains(v) { return true }
            if (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v) || (0xFE10...0xFE19).contains(v) { return true }
            if (0xFE30...0xFE6F).contains(v) || (0xFF00...0xFF60).contains(v) || (0xFFE0...0xFFE6).contains(v) { return true }
            if (0x1B000...0x1B2FF).contains(v) || (0x1F200...0x1F2FF).contains(v) || (0x20000...0x3FFFD).contains(v) { return true }
            return false
        }
    }

    public private(set) var cols: Int
    public private(set) var rows: Int
    public private(set) var lines: [[Cell]]
    public private(set) var cursorX = 0
    public private(set) var cursorY = 0

    /// 是否处于备用屏（vim/top 等全屏程序通常使用）。
    public private(set) var isAlternateScreen = false
    /// 光标是否可见（DECTCEM ?25）。
    public private(set) var cursorVisible = true
    /// 滚动缓冲（最旧在前，最多 maxScrollback 行）。
    public private(set) var scrollback: [[Cell]] = []
    public let maxScrollback: Int
    /// 鼠标跟踪模式。
    public enum MouseTracking: Equatable, Sendable {
        case off, click, drag, any
    }
    public private(set) var mouseTracking: MouseTracking = .off
    /// SGR 鼠标扩展模式（?1006）。否则使用 X10 经典编码。
    public private(set) var sgrMouseMode = false
    /// urxvt 鼠标扩展模式（?1015）。
    public private(set) var urxvtMouseMode = false
    /// OSC 52 写入剪贴板时回调（文本已解码，base64 已解开）。
    public var onClipboardWrite: ((String) -> Void)?

    private var fg: UInt8 = 16
    private var bg: UInt8 = 16
    private var fgColor: TermColor = .default
    private var bgColor: TermColor = .default
    private var bold = false
    private var underline = false
    private var reverse = false
    private var savedX = 0
    private var savedY = 0
    private var scrollTop = 0
    private var scrollBottom: Int = 0

    private enum State {
        case normal, escape, csi, osc, oscEscape, charset
    }
    private var state: State = .normal
    private var csi = ""
    private var osc = ""
    /// 跨 feed(Data) 调用缓存尚未完成的 UTF-8 序列字节。
    private var pendingUTF8 = Data()
    /// 最近写入的单元格，用于把跨块到达的组合标记/ZWJ 合并回前一个字素簇。
    private var lastWritten: (row: Int, col: Int, width: Int)?
    /// 切到备用屏时保存主屏状态。
    private var savedMain: (lines: [[Cell]], cursorX: Int, cursorY: Int)?

    public init(cols: Int = 120, rows: Int = 32, maxScrollback: Int = 1000) {
        self.cols = cols
        self.rows = rows
        self.maxScrollback = max(0, maxScrollback)
        self.lines = Array(repeating: Array(repeating: Cell(), count: cols), count: rows)
        self.scrollBottom = rows - 1
    }

    // MARK: - 尺寸

    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        self.cols = cols
        self.rows = rows
        lines = Self.fit(lines, cols: cols, rows: rows)
        for y in 0..<rows { normalizeWideContinuations(in: y) }
        if let main = savedMain {
            // 备用屏期间改变窗口大小：主屏缓冲也按新尺寸裁剪/扩展，避免退出备用屏后越界。
            savedMain = (Self.fit(main.lines, cols: cols, rows: rows),
                         min(cols - 1, max(0, main.cursorX)),
                         min(rows - 1, max(0, main.cursorY)))
        }
        cursorX = min(cursorX, cols - 1)
        cursorY = min(cursorY, rows - 1)
        scrollTop = 0
        scrollBottom = rows - 1
        lastWritten = nil
    }

    private static func fit(_ existing: [[Cell]], cols: Int, rows: Int) -> [[Cell]] {
        var out: [[Cell]] = []
        out.reserveCapacity(rows)
        for y in 0..<rows {
            if y < existing.count {
                var line = existing[y]
                if line.count > cols { line = Array(line[..<cols]) }
                else if line.count < cols { line += Array(repeating: Cell(), count: cols - line.count) }
                out.append(line)
            } else {
                out.append(Array(repeating: Cell(), count: cols))
            }
        }
        return out
    }

    // MARK: - 输入解析

    /// 输入一组字节（UTF-8 解码后逐字符解析）。
    public func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        if !pendingUTF8.isEmpty {
            pendingUTF8.append(data)
            let text = decodeCompleteUTF8(&pendingUTF8)
            feed(text)
            return
        }
        var buffer = data
        let text = decodeCompleteUTF8(&buffer)
        pendingUTF8 = buffer
        feed(text)
    }

    /// 只解码完整的 UTF-8 序列，把尾部不完整字节留在 buffer 中供下次拼接。
    private func decodeCompleteUTF8(_ buffer: inout Data) -> String {
        var complete = buffer
        var cut = buffer.count
        var i = 0
        while i < buffer.count {
            let b = buffer[i]
            let length: Int
            if b < 0x80 { length = 1 }
            else if (b & 0xE0) == 0xC0 { length = 2 }
            else if (b & 0xF0) == 0xE0 { length = 3 }
            else if (b & 0xF8) == 0xF0 { length = 4 }
            else { length = 1 } // 非法起始字节：按替换字符消费，避免卡住缓冲
            if length > 1 {
                // 后续字节必须是 10xxxxxx；否则这是截断的非法序列，只消费前导字节，
                // 不能把紧随其后的 ESC/ASCII（如 0x1B）当作 UTF-8 续字节吞掉。
                let available = min(length, buffer.count - i)
                var valid = true
                for k in 1..<available where (buffer[i + k] & 0xC0) != 0x80 {
                    valid = false
                    break
                }
                if !valid {
                    i += 1
                    continue
                }
                if i + length > buffer.count {
                    cut = i
                    break
                }
            }
            i += length
        }
        if cut < buffer.count {
            complete = buffer.prefix(cut)
            buffer = Data(buffer[cut...])
        } else {
            buffer.removeAll(keepingCapacity: true)
        }
        return String(decoding: complete, as: UTF8.self)
    }

    public func feed(_ text: String) {
        for ch in text {
            // Swift 把 CRLF 当作一个 Character；终端语义上是 CR + LF 两个控制符。
            if ch == "\r\n" {
                handleControl("\r")
                handleControl("\n")
            } else {
                feed(ch)
            }
        }
    }

    private func handleControl(_ ch: Character) {
        switch ch {
        case "\r": lastWritten = nil; cursorX = 0
        case "\n": lastWritten = nil; newline()
        case "\u{08}": lastWritten = nil; cursorX = max(0, cursorX - 1)
        case "\t": lastWritten = nil; cursorX = min(cols - 1, (cursorX / 8 + 1) * 8)
        case "\u{07}": break
        case "\u{7F}": lastWritten = nil // DEL 不显示
        default:
            if ch < "\u{20}" { lastWritten = nil; return }
            put(ch)
        }
    }

    private func feed(_ ch: Character) {
        switch state {
        case .osc:
            if ch == "\u{07}" {
                finishOSC()
                state = .normal
            } else if ch == "\u{1B}" {
                state = .oscEscape
            } else {
                osc.append(ch)
            }
            return
        case .oscEscape:
            // ESC \ 结束 OSC；其他 ESC 后续序列开始新序列。
            if ch == "\\" { finishOSC() }
            state = .normal
            return
        case .charset:
            state = .normal
            return
        case .escape:
            handleEscape(ch)
            return
        case .csi:
            if ch >= "@" && ch <= "~" {
                handleCSI(body: csi, final: ch)
                csi = ""
                state = .normal
            } else {
                csi.append(ch)
            }
            return
        case .normal:
            break
        }

        switch ch {
        case "\u{1B}": lastWritten = nil; state = .escape
        default: handleControl(ch)
        }
    }

    private func finishOSC() {
        handleOSC(osc)
        osc = ""
    }

    private func handleOSC(_ body: String) {
        // OSC 52: 剪贴板访问；格式 52 ; <selection> ; <base64>
        let parts = body.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "52" else { return }
        let selection = parts[1]
        let payload = parts[2]
        // 忽略查询（payload == "?"）以保持只读模型
        if payload == "?" { return }
        guard selection.isEmpty || selection.contains("c") || selection.contains("p") else { return }
        if let data = Data(base64Encoded: payload), let text = String(data: data, encoding: .utf8) {
            onClipboardWrite?(text)
        }
    }

    private func handleEscape(_ ch: Character) {
        switch ch {
        case "[": csi = ""; state = .csi
        case "]": osc = ""; state = .osc
        case "(", ")", "*", "+": state = .charset
        case "7": saveCursor(); state = .normal
        case "8": restoreCursor(); state = .normal
        case "M": // reverse index：在滚动区域顶行向上滚
            if cursorY == scrollTop { scrollDown(lines: &lines) } else { cursorY = max(0, cursorY - 1) }
            state = .normal
        case "D": // 索引：向下移动，在滚动区域底行滚动
            if cursorY == scrollBottom { scrollUp() } else { cursorY = min(rows - 1, cursorY + 1) }
            state = .normal
        case "E": cursorX = 0; if cursorY == scrollBottom { scrollUp() } else { cursorY = min(rows - 1, cursorY + 1) }
            state = .normal
        case "=", ">": state = .normal // 键盘应用/普通模式，忽略
        default: state = .normal
        }
    }

    private func saveCursor() {
        savedX = cursorX
        savedY = cursorY
    }

    private func restoreCursor() {
        cursorX = min(cols - 1, max(0, savedX))
        cursorY = min(rows - 1, max(0, savedY))
    }

    private func newline() {
        if cursorY == scrollBottom {
            scrollUp()
        } else {
            cursorY = min(rows - 1, cursorY + 1)
        }
    }

    /// 光标在滚动区域底行时上滚一行：顶行滚出，若在主屏则写入 scrollback。
    private func scrollUp() {
        let top = scrollTop
        let bottom = scrollBottom
        guard top <= bottom, top >= 0, bottom < rows else { return }
        if top == 0 && !isAlternateScreen {
            let removed = lines.removeFirst()
            scrollback.append(removed)
            if scrollback.count > maxScrollback {
                scrollback.removeFirst(scrollback.count - maxScrollback)
            }
        } else {
            lines.remove(at: top)
        }
        lines.insert(Array(repeating: Cell(), count: cols), at: bottom)
    }

    /// 在滚动区域顶行之上插入一行（向下滚）。
    private func scrollDown(lines buffer: inout [[Cell]]) {
        let top = scrollTop
        let bottom = scrollBottom
        guard top <= bottom, top >= 0, bottom < rows else { return }
        buffer.remove(at: bottom)
        buffer.insert(Array(repeating: Cell(), count: cols), at: top)
    }

    private func put(_ ch: Character) {
        if mergeWithLastWritten(ch) { return }
        let measured = Cell.measureDisplayWidth(ch)
        // 无处可附着的孤立组合标记/变体选择符不占格，避免覆盖当前单元格。
        guard measured > 0 else { return }
        let width = max(1, min(measured, 2))
        if cursorX + width > cols {
            cursorX = 0
            newline()
        }
        for x in cursorX..<(cursorX + width) {
            eraseWideChar(covering: x)
        }
        var cell = Cell(ch: ch, fg: fg, bg: bg, fgColor: fgColor, bgColor: bgColor,
                        bold: bold, underline: underline, reverse: reverse)
        cell.displayWidth = width
        lines[cursorY][cursorX] = cell
        for x in (cursorX + 1)..<min(cols, cursorX + width) {
            var cont = Cell()
            cont.isWideContinuation = true
            cont.displayWidth = 0
            lines[cursorY][x] = cont
        }
        lastWritten = (cursorY, cursorX, width)
        cursorX += width
    }

    /// 跨 feed 拆分的字素簇（如 ZWJ emoji、带肤色/变体选择符/组合重音）到达时并回前一个单元格。
    private func mergeWithLastWritten(_ ch: Character) -> Bool {
        guard let last = lastWritten, last.row == cursorY, cursorX == last.col + last.width,
              last.row >= 0, last.row < rows, last.col >= 0, last.col < cols else { return false }
        let previous = lines[last.row][last.col]
        guard !previous.isWideContinuation, previous.displayWidth == last.width,
              Cell.isGraphemeExtender(ch, previous: previous.ch) else { return false }
        let merged = Character(String(previous.ch) + String(ch))
        let newWidth = max(1, min(Cell.measureDisplayWidth(merged), 2))
        let delta = newWidth - last.width
        if delta == 0 {
            lines[last.row][last.col].ch = merged
            return true
        }
        guard delta > 0, cursorX + delta <= cols else { return false }
        lines[last.row][last.col].ch = merged
        lines[last.row][last.col].displayWidth = newWidth
        for x in (last.col + last.width)..<(last.col + newWidth) {
            var cont = Cell()
            cont.isWideContinuation = true
            cont.displayWidth = 0
            lines[last.row][x] = cont
        }
        lastWritten = (last.row, last.col, newWidth)
        cursorX += delta
        return true
    }

    /// 覆盖宽字符任一半时同时清掉另一半，避免留下孤立续格或半个字形。
    private func eraseWideChar(covering x: Int) {
        guard cursorY >= 0, cursorY < rows, x >= 0, x < cols else { return }
        let cell = lines[cursorY][x]
        if cell.isWideContinuation {
            if x > 0, !lines[cursorY][x - 1].isWideContinuation, lines[cursorY][x - 1].displayWidth == 2 {
                lines[cursorY][x - 1] = Cell()
            }
            lines[cursorY][x] = Cell()
        } else if cell.displayWidth == 2 {
            if x + 1 < cols, lines[cursorY][x + 1].isWideContinuation {
                lines[cursorY][x + 1] = Cell()
            }
            lines[cursorY][x] = Cell()
        }
    }

    // MARK: - CSI

    private func handleCSI(body raw: String, final: Character) {
        var body = raw
        var privateMarker: Character?
        if let first = body.first, first == "?" || first == ">" || first == "!" {
            privateMarker = first
            body.removeFirst()
        }
        let parts = body.isEmpty ? [] : body.split(separator: ";").map(String.init)
        func p(_ i: Int, _ def: Int) -> Int {
            guard i < parts.count, !parts[i].isEmpty, let v = Int(parts[i]) else { return def }
            return v
        }

        if privateMarker == "?" {
            handlePrivateCSI(final: final, parts: parts)
            return
        }

        switch final {
        case "m": handleSGR(parts)
        case "A": cursorY = max(0, cursorY - max(1, p(0, 1)))
        case "B": cursorY = min(rows - 1, cursorY + max(1, p(0, 1)))
        case "C": cursorX = min(cols - 1, cursorX + max(1, p(0, 1)))
        case "D": cursorX = max(0, cursorX - max(1, p(0, 1)))
        case "E": cursorY = min(rows - 1, cursorY + max(1, p(0, 1))); cursorX = 0
        case "F": cursorY = max(0, cursorY - max(1, p(0, 1))); cursorX = 0
        case "G": cursorX = max(0, min(cols - 1, p(0, 1) - 1))
        case "d": cursorY = max(0, min(rows - 1, p(0, 1) - 1))
        case "H", "f":
            cursorY = max(0, min(rows - 1, p(0, 1) - 1))
            cursorX = max(0, min(cols - 1, p(1, 1) - 1))
        case "J": clearDisplay(p(0, 0))
        case "K": clearLine(p(0, 0))
        case "s": saveCursor()
        case "u": restoreCursor()
        case "r": // DECSTBM 滚动区域
            let top = max(1, p(0, 1))
            let bottom = min(rows, p(1, rows))
            if top < bottom {
                scrollTop = top - 1
                scrollBottom = bottom - 1
            } else {
                scrollTop = 0
                scrollBottom = rows - 1
            }
            cursorX = 0; cursorY = 0
        case "L": // IL 插入行
            let n = max(1, p(0, 1))
            for _ in 0..<n where cursorY >= scrollTop && cursorY <= scrollBottom {
                lines.remove(at: scrollBottom)
                lines.insert(Array(repeating: Cell(), count: cols), at: cursorY)
            }
        case "M": // DL 删除行
            let n = max(1, p(0, 1))
            for _ in 0..<n where cursorY >= scrollTop && cursorY <= scrollBottom {
                lines.remove(at: cursorY)
                lines.insert(Array(repeating: Cell(), count: cols), at: scrollBottom)
            }
        case "P": // DCH 删除字符
            let n = max(1, p(0, 1))
            for _ in 0..<n {
                guard cursorX < cols, cursorY < rows else { break }
                lines[cursorY].remove(at: cursorX)
                lines[cursorY].append(Cell())
            }
            normalizeWideContinuations(in: cursorY)
        case "@": // ICH 插入字符
            let n = max(1, p(0, 1))
            for _ in 0..<n {
                guard cursorX < cols, cursorY < rows else { break }
                lines[cursorY].insert(Cell(), at: cursorX)
                lines[cursorY].removeLast()
            }
            normalizeWideContinuations(in: cursorY)
        case "X": // ECH 擦除字符
            let n = max(1, p(0, 1))
            guard cursorY < rows else { break }
            for x in cursorX..<min(cols, cursorX + n) { lines[cursorY][x] = Cell() }
            normalizeWideContinuations(in: cursorY)
        default: break
        }
    }

    /// DEC 私有模式（? 前缀）。
    private func handlePrivateCSI(final: Character, parts: [String]) {
        guard final == "h" || final == "l" else { return }
        let enable = final == "h"
        for part in parts {
            guard let mode = Int(part) else { continue }
            switch mode {
            case 25: // DECTCEM 光标可见性
                cursorVisible = enable
            case 1000: mouseTracking = enable ? .click : .off
            case 1002: if enable { mouseTracking = .drag } else if mouseTracking == .drag { mouseTracking = .off }
            case 1003: if enable { mouseTracking = .any } else if mouseTracking == .any { mouseTracking = .off }
            case 1006: sgrMouseMode = enable
            case 1015: urxvtMouseMode = enable
            case 1049: // 备用屏 + 保存/恢复光标
                if enable { enterAlternateScreen(saveCursor: true) } else { leaveAlternateScreen(restoreCursor: true) }
            case 1047:
                if enable { enterAlternateScreen(saveCursor: false) } else { leaveAlternateScreen(restoreCursor: false) }
            case 1048:
                if enable { saveCursor() } else { restoreCursor() }
            default:
                break
            }
        }
    }

    private func enterAlternateScreen(saveCursor: Bool) {
        guard !isAlternateScreen else { return }
        if saveCursor { self.saveCursor() }
        savedMain = (lines, cursorX, cursorY)
        lines = Array(repeating: Array(repeating: Cell(), count: cols), count: rows)
        cursorX = 0; cursorY = 0
        scrollTop = 0; scrollBottom = rows - 1
        isAlternateScreen = true
        lastWritten = nil
    }

    private func leaveAlternateScreen(restoreCursor: Bool) {
        guard isAlternateScreen else { return }
        if let main = savedMain {
            lines = main.lines
            for y in 0..<rows { normalizeWideContinuations(in: y) }
            if restoreCursor {
                cursorX = min(cols - 1, max(0, main.cursorX))
                cursorY = min(rows - 1, max(0, main.cursorY))
            }
        }
        savedMain = nil
        isAlternateScreen = false
        scrollTop = 0; scrollBottom = rows - 1
        lastWritten = nil
    }

    // MARK: - SGR

    /// 展开冒号分隔的 SGR 子参数（如 `38:2::255:0:0` / `38:5:196`）为分号形式。
    private func normalizeSGR(_ parts: [String]) -> [String] {
        var merged: [String] = []
        for part in parts {
            guard part.contains(":") else {
                merged.append(part)
                continue
            }
            let sub = part.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            if let first = sub.first, first == "38" || first == "48" {
                if sub.count >= 6 {
                    // 38:2:<colorspace>:r:g:b（colorspace 可为空）
                    merged += [first, sub[1], sub[3], sub[4], sub[5]]
                } else if sub.count == 5 {
                    merged += [first, sub[1], sub[2], sub[3], sub[4]]
                } else {
                    merged += sub
                }
            } else {
                merged += sub
            }
        }
        return merged
    }

    private func handleSGR(_ rawParts: [String]) {
        let parts = rawParts.contains(where: { $0.contains(":") }) ? normalizeSGR(rawParts) : rawParts
        if parts.isEmpty { resetSGR(); return }
        var i = 0
        while i < parts.count {
            let code = Int(parts[i]) ?? 0
            i += 1
            switch code {
            case 0: resetSGR()
            case 1: bold = true
            case 4: underline = true
            case 7: reverse = true
            case 21, 22: bold = false
            case 24: underline = false
            case 27: reverse = false
            case 39: fg = 16; fgColor = .default
            case 49: bg = 16; bgColor = .default
            case 30...37:
                let idx = code - 30 + (bold ? 8 : 0)
                fg = UInt8(idx); fgColor = .palette(UInt8(idx))
            case 90...97:
                fg = UInt8(code - 90 + 8); fgColor = .palette(fg)
            case 40...47:
                bg = UInt8(code - 40); bgColor = .palette(bg)
            case 100...107:
                bg = UInt8(code - 100 + 8); bgColor = .palette(bg)
            case 38, 48:
                let isForeground = code == 38
                if i < parts.count, parts[i] == "5", i + 1 < parts.count {
                    let idx = max(0, min(255, Int(parts[i + 1]) ?? 0))
                    let color = TermColor.palette(UInt8(idx))
                    if isForeground {
                        fgColor = color
                        fg = idx < 16 ? UInt8(idx) : 16
                    } else {
                        bgColor = color
                        bg = idx < 16 ? UInt8(idx) : 16
                    }
                    i += 2
                } else if i < parts.count, parts[i] == "2", i + 3 < parts.count {
                    let r = UInt8(max(0, min(255, Int(parts[i + 1]) ?? 0)))
                    let g = UInt8(max(0, min(255, Int(parts[i + 2]) ?? 0)))
                    let b = UInt8(max(0, min(255, Int(parts[i + 3]) ?? 0)))
                    let color = TermColor.rgb(r, g, b)
                    if isForeground {
                        fgColor = color; fg = 16
                    } else {
                        bgColor = color; bg = 16
                    }
                    i += 4
                }
                // 其他 38/48 子模式忽略
                while i < parts.count {
                    let nxt = Int(parts[i]) ?? 0
                    if nxt == 38 || nxt == 48 { break }
                    i += 1
                }
            default: break
            }
        }
    }

    private func resetSGR() {
        fg = 16; bg = 16
        fgColor = .default; bgColor = .default
        bold = false; underline = false; reverse = false
    }

    // MARK: - 清屏/清行

    private func clearDisplay(_ mode: Int) {
        switch mode {
        case 0:
            clearLine(0)
            for y in (cursorY + 1)..<rows { lines[y] = Array(repeating: Cell(), count: cols) }
        case 1:
            clearLine(1)
            if cursorY > 0 { for y in 0..<cursorY { lines[y] = Array(repeating: Cell(), count: cols) } }
        case 2:
            for y in 0..<rows { lines[y] = Array(repeating: Cell(), count: cols) }
            // 清屏不移动光标（真实终端行为：仅清内容，光标位置保持）
        case 3:
            for y in 0..<rows { lines[y] = Array(repeating: Cell(), count: cols) }
            scrollback.removeAll()
        default: break
        }
    }

    private func clearLine(_ mode: Int) {
        guard cursorY < rows else { return }
        // 宽字符写到右边界后 cursorX 可以等于 cols，直接构造 cols...(cols-1) 会崩溃。
        let x0 = min(max(cursorX, 0), cols - 1)
        let from: Int
        let to: Int
        switch mode {
        case 0: from = x0; to = cols - 1
        case 1: from = 0; to = x0
        default: from = 0; to = cols - 1
        }
        guard from <= to else { return }
        for x in from...to where x >= 0 && x < cols {
            lines[cursorY][x] = Cell()
        }
        normalizeWideContinuations(in: cursorY)
    }

    /// 行内插入/删除/擦除后重建宽字符占位，避免遗留孤立的续格或半个字符。
    private func normalizeWideContinuations(in row: Int) {
        guard row >= 0, row < rows else { return }
        var x = 0
        while x < cols {
            let cell = lines[row][x]
            if cell.isWideContinuation {
                lines[row][x] = Cell()
                x += 1
                continue
            }
            if cell.displayWidth == 2 {
                if x + 1 < cols, lines[row][x + 1].isWideContinuation {
                    lines[row][x + 1].displayWidth = 0
                    x += 2
                    continue
                }
                // 宽字符被截断一半时整体擦除，而不是把半个字形压成单列。
                lines[row][x] = Cell()
            }
            x += 1
        }
    }

    // MARK: - 输出视图

    /// 当前屏渲染为纯文本（供测试与无障碍；UI 可用 Cell 网格着色渲染）。
    public var plainText: String {
        var out = ""
        for (i, line) in lines.enumerated() {
            let text = Self.text(of: line)
            if !text.isEmpty || i == cursorY {
                out += text + "\n"
            }
        }
        return out
    }

    /// 滚动缓冲 + 当前屏的完整纯文本。
    public var fullText: String {
        var out = ""
        for line in scrollback {
            out += Self.text(of: line) + "\n"
        }
        out += plainText
        return out
    }

    /// 纯文本视图跳过宽字符的占位续格，避免导出时在 CJK/emoji 后多出空格。
    private static func text(of line: [Cell]) -> String {
        String(line.compactMap { $0.isWideContinuation ? nil : $0.ch }).trimmingTrailingWhitespace
    }

    public func clear() {
        lines = Array(repeating: Array(repeating: Cell(), count: cols), count: rows)
        cursorX = 0; cursorY = 0
        resetSGR()
        isAlternateScreen = false
        savedMain = nil
        scrollTop = 0; scrollBottom = rows - 1
        pendingUTF8.removeAll()
        lastWritten = nil
        state = .normal
        csi = ""
        osc = ""
    }

    /// 清空滚动缓冲。
    public func clearScrollback() {
        scrollback.removeAll()
    }

    // MARK: - 鼠标事件编码（UI 调用后写入 PTY）

    /// 把鼠标事件编码为终端转义序列；若应用未开启对应鼠标模式则返回 nil。
    public func encodeMouseEvent(_ event: TermMouseEvent) -> String? {
        guard mouseTracking != .off else { return nil }
        if mouseTracking == .click && event.kind == .move { return nil }
        // SGR 模式：\e[<btn;x;yM（按下）/ m（释放）
        let col = max(1, min(cols, event.col + 1))
        let row = max(1, min(rows, event.row + 1))
        if sgrMouseMode {
            let button = sgrButtonCode(event)
            let suffix: Character = (event.kind == .release) ? "m" : "M"
            return "\u{1B}[<\(button);\(col);\(row)\(suffix)"
        }
        if urxvtMouseMode {
            let button = sgrButtonCode(event)
            return "\u{1B}[\(button + 32);\(col);\(row)M"
        }
        // 经典 X10：\e[M <btn+32> <x+32> <y+32>
        let button = x10ButtonCode(event)
        guard let b = UnicodeScalar(button + 32), let x = UnicodeScalar(col + 32), let y = UnicodeScalar(row + 32) else { return nil }
        return "\u{1B}[M\(Character(b))\(Character(x))\(Character(y))"
    }

    private func sgrButtonCode(_ event: TermMouseEvent) -> Int {
        var button: Int
        switch event.kind {
        case .wheelUp: return 64 + (event.shift ? 4 : 0) + (event.meta ? 8 : 0) + (event.control ? 16 : 0)
        case .wheelDown: return 65 + (event.shift ? 4 : 0) + (event.meta ? 8 : 0) + (event.control ? 16 : 0)
        default: break
        }
        switch event.button {
        case .left: button = 0
        case .middle: button = 1
        case .right: button = 2
        case .none: button = event.kind == .move ? 3 : 0
        }
        if event.kind == .move { button += 32 }
        if event.shift { button += 4 }
        if event.meta { button += 8 }
        if event.control { button += 16 }
        return button
    }

    private func x10ButtonCode(_ event: TermMouseEvent) -> Int {
        switch event.kind {
        case .wheelUp: return 64
        case .wheelDown: return 65
        default: break
        }
        switch event.button {
        case .left: return 0
        case .middle: return 1
        case .right: return 2
        case .none: return 3
        }
    }
}

private extension String {
    var trimmingTrailingWhitespace: String {
        var s = self
        while s.last == " " { s.removeLast() }
        return s
    }
}
