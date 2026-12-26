import Foundation

/// 终端屏幕模型 + 基础 VT/ANSI 解析器（供 PTY 输出渲染）。
/// 支持：换行/回车/退格/制表、CSI 光标移动/定位/清屏/清行、SGR 16/256 色。
public final class TermScreen {
    public struct Cell: Equatable, Hashable {
        public var ch: Character = " "
        public var fg: UInt8 = 16   // 0..15 调色板；16 = 默认
        public var bg: UInt8 = 16
        public init() {}
        public init(ch: Character, fg: UInt8 = 16, bg: UInt8 = 16) {
            self.ch = ch
            self.fg = fg
            self.bg = bg
        }
    }

    public private(set) var cols: Int
    public private(set) var rows: Int
    public private(set) var lines: [[Cell]]
    public private(set) var cursorX = 0
    public private(set) var cursorY = 0

    private var fg: UInt8 = 16
    private var bg: UInt8 = 16
    private var bold = false
    private var savedX = 0
    private var savedY = 0

    private enum State {
        case normal, escape, csi, osc, oscEscape, charset
    }
    private var state: State = .normal
    private var csi = ""
    private var osc = ""

    public init(cols: Int = 120, rows: Int = 32) {
        self.cols = cols
        self.rows = rows
        self.lines = Array(repeating: Array(repeating: Cell(), count: cols), count: rows)
    }

    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        self.cols = cols
        self.rows = rows
        // 保留已有内容，按新尺寸裁剪/扩展
        var newLines: [[Cell]] = []
        for y in 0..<rows {
            var line: [Cell]
            if y < lines.count {
                line = lines[y]
                if line.count > cols { line = Array(line[..<cols]) }
                else if line.count < cols { line += Array(repeating: Cell(), count: cols - line.count) }
            } else {
                line = Array(repeating: Cell(), count: cols)
            }
            newLines.append(line)
        }
        lines = newLines
        cursorX = min(cursorX, cols - 1)
        cursorY = min(cursorY, rows - 1)
    }

    /// 输入一组字节（UTF-8 解码后逐字符解析）。
    public func feed(_ data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        for ch in text { feed(ch) }
    }

    public func feed(_ text: String) {
        for ch in text { feed(ch) }
    }

    private func feed(_ ch: Character) {
        switch state {
        case .osc:
            if ch == "\u{07}" { osc = ""; state = .normal }
            else if ch == "\u{1B}" { state = .oscEscape }
            else { osc.append(ch) }
            return
        case .oscEscape:
            state = (ch == "\\") ? .normal : .osc
            if state == .normal { osc = "" }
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
        case "\u{1B}": state = .escape
        case "\r": cursorX = 0
        case "\n": newline()
        case "\u{08}": cursorX = max(0, cursorX - 1)
        case "\t": cursorX = min(cols - 1, (cursorX / 8 + 1) * 8)
        case "\u{07}": break
        default:
            if ch < "\u{20}" { return }
            put(ch)
        }
    }

    private func handleEscape(_ ch: Character) {
        switch ch {
        case "[": csi = ""; state = .csi
        case "]": osc = ""; state = .osc
        case "(", ")", "*", "+": state = .charset
        case "7": savedX = cursorX; savedY = cursorY; state = .normal
        case "8": cursorX = savedX; cursorY = savedY; state = .normal
        case "M": cursorY = max(0, cursorY - 1); state = .normal
        default: state = .normal
        }
    }

    private func newline() {
        cursorY += 1
        if cursorY >= rows {
            lines.removeFirst()
            lines.append(Array(repeating: Cell(), count: cols))
            cursorY = rows - 1
        }
    }

    private func put(_ ch: Character) {
        if cursorX >= cols { cursorX = 0; newline() }
        lines[cursorY][cursorX] = Cell(ch: ch, fg: fg, bg: bg)
        cursorX += 1
    }

    private func handleCSI(body raw: String, final: Character) {
        var body = raw
        if body.hasPrefix("?") { body.removeFirst() }
        let parts = body.isEmpty ? [] : body.split(separator: ";").map(String.init)
        func p(_ i: Int, _ def: Int) -> Int {
            guard i < parts.count, !parts[i].isEmpty, let v = Int(parts[i]) else { return def }
            return v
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
        case "s": savedX = cursorX; savedY = cursorY
        case "u": cursorX = savedX; cursorY = savedY
        default: break
        }
    }

    private func handleSGR(_ parts: [String]) {
        if parts.isEmpty { fg = 16; bg = 16; bold = false; return }
        var i = 0
        while i < parts.count {
            let code = Int(parts[i]) ?? 0
            i += 1
            switch code {
            case 0: fg = 16; bg = 16; bold = false
            case 1: bold = true
            case 22: bold = false
            case 39: fg = 16
            case 49: bg = 16
            case 30...37: fg = UInt8(code - 30 + (bold ? 8 : 0))
            case 90...97: fg = UInt8(code - 90 + 8)
            case 40...47: bg = UInt8(code - 40)
            case 100...107: bg = UInt8(code - 100 + 8)
            case 38, 48:
                if i < parts.count, parts[i] == "5", i + 1 < parts.count {
                    let idx = Int(parts[i + 1]) ?? 0
                    let value: UInt8 = idx >= 0 && idx < 16 ? UInt8(idx) : 16
                    if code == 38 { fg = value } else { bg = value }
                    i += 2
                } else if i < parts.count, parts[i] == "2" {
                    // 真彩色暂用默认色；后续可按 RGB 扩展 Cell
                    if code == 38 { fg = 16 } else { bg = 16 }
                    i += 4
                }
            default: break
            }
        }
    }

    private func clearDisplay(_ mode: Int) {
        switch mode {
        case 0:
            clearLine(0)
            for y in (cursorY + 1)..<rows { lines[y] = Array(repeating: Cell(), count: cols) }
        case 1:
            clearLine(1)
            for y in 0..<cursorY { lines[y] = Array(repeating: Cell(), count: cols) }
        case 2, 3:
            for y in 0..<rows { lines[y] = Array(repeating: Cell(), count: cols) }
            cursorX = 0; cursorY = 0
        default: break
        }
    }

    private func clearLine(_ mode: Int) {
        guard cursorY < rows else { return }
        let from = mode == 1 ? 0 : cursorX
        let to = mode == 0 ? cols - 1 : cols - 1
        for x in from...to where x < cols {
            lines[cursorY][x] = Cell()
        }
    }

    /// 渲染为纯文本（供测试与无障碍；UI 可用 Cell 网格着色渲染）。
    public var plainText: String {
        var out = ""
        for (i, line) in lines.enumerated() {
            let text = String(line.map { $0.ch }).trimmingTrailingWhitespace
            if !text.isEmpty || i == cursorY {
                out += text + "\n"
            }
        }
        return out
    }

    public func clear() {
        lines = Array(repeating: Array(repeating: Cell(), count: cols), count: rows)
        cursorX = 0; cursorY = 0
        fg = 16; bg = 16; bold = false
    }
}

private extension String {
    var trimmingTrailingWhitespace: String {
        var s = self
        while s.last == " " { s.removeLast() }
        return s
    }
}
