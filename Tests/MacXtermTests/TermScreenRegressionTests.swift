import XCTest
import AppKit
@testable import MacXterm

final class TermScreenRegressionTests: XCTestCase {

    // MARK: - X10 鼠标坐标必须按原始字节编码

    func testX10MouseEncodingUsesRawBytesForWideScreens() {
        let screen = TermScreen(cols: 120, rows: 30)
        screen.feed("\u{1B}[?1000h")
        // 列/行 + 32 超过 127 时仍是有效 X10 坐标，必须输出原始字节而不是 UTF-8 双字节标量。
        let data = screen.encodeMouseEventData(TermMouseEvent(kind: .press, button: .left, col: 100, row: 5))
        XCTAssertEqual(data, Data([0x1B, 0x5B, 0x4D, 32, 133, 38]))
        // 经典小坐标的字节帧与字符串 API 一致。
        let legacy = screen.encodeMouseEventData(TermMouseEvent(kind: .press, button: .left, col: 2, row: 3))
        XCTAssertEqual(legacy, Data([0x1B, 0x5B, 0x4D, 32, 35, 36]))
        // 96–223 列均为有效位置（坐标先按屏幕宽度截断）；224 列起字节溢出，返回 nil。
        let wide = TermScreen(cols: 240, rows: 30)
        wide.feed("\u{1B}[?1000h")
        XCTAssertNotNil(wide.encodeMouseEventData(TermMouseEvent(kind: .press, button: .left, col: 222, row: 0)))
        XCTAssertEqual(wide.encodeMouseEventData(TermMouseEvent(kind: .press, button: .left, col: 222, row: 0)),
                       Data([0x1B, 0x5B, 0x4D, 32, 255, 33]))
        XCTAssertNil(wide.encodeMouseEventData(TermMouseEvent(kind: .press, button: .left, col: 223, row: 0)))
        // SGR 模式是纯 ASCII 十进制文本，宽坐标不受字节限制。
        screen.feed("\u{1B}[?1006h")
        let sgr = screen.encodeMouseEventData(TermMouseEvent(kind: .press, button: .left, col: 119, row: 29))
        XCTAssertEqual(sgr, Data("\u{1B}[<0;120;30M".utf8))
    }

    // MARK: - SGR 38/48 扩展色不得吞掉后续参数

    func testSGR256ColorDoesNotSwallowFollowingParameters() {
        let screen = TermScreen(cols: 20, rows: 5)
        // 38;5;196 后跟随 44（蓝背景）与 1（粗体）：三者都必须生效。
        screen.feed("\u{1B}[38;5;196;44;1mA")
        let a = screen.lines[0][0]
        XCTAssertEqual(a.ch, "A")
        XCTAssertEqual(a.fgColor, .palette(196))
        XCTAssertEqual(a.bgColor, .palette(4))
        XCTAssertTrue(a.bold)
    }

    func testSGRTrueColorDoesNotSwallowFollowingParameters() {
        let screen = TermScreen(cols: 20, rows: 5)
        // 48;2;r;g;b 后跟随 32（绿前景）与 4（下划线）。
        screen.feed("\u{1B}[48;2;10;20;30;32;4mB")
        let b = screen.lines[0][0]
        XCTAssertEqual(b.bgColor, .rgb(10, 20, 30))
        XCTAssertEqual(b.fgColor, .palette(2))
        XCTAssertTrue(b.underline)
    }

    func testSGRExtendedColorWithLeadingZeroSubParameter() {
        let screen = TermScreen(cols: 20, rows: 5)
        // xterm 接受带前导零的子参数（05 == 5）。
        screen.feed("\u{1B}[38;05;9mC")
        XCTAssertEqual(screen.lines[0][0].fgColor, .palette(9))
        XCTAssertEqual(screen.lines[0][0].fg, 9)
    }

    func testSGRUnknownExtendedSubmodeSkipsItsTokensOnly() {
        let screen = TermScreen(cols: 20, rows: 5)
        // 38;7;1 不是合法扩展色：其 token 被跳过，7/1 不得被当作独立 SGR 码应用。
        screen.feed("\u{1B}[38;7;1mD")
        let d = screen.lines[0][0]
        XCTAssertEqual(d.ch, "D")
        XCTAssertFalse(d.reverse)
        XCTAssertFalse(d.bold)
    }

    func testSGRExtendedColorSequenceContinuesAfterNext38() {
        let screen = TermScreen(cols: 20, rows: 5)
        // 两个扩展色连用：第二个 38 必须被继续处理。
        screen.feed("\u{1B}[38;5;196mA\u{1B}[38;5;46mB")
        XCTAssertEqual(screen.lines[0][0].fgColor, .palette(196))
        XCTAssertEqual(screen.lines[0][1].fgColor, .palette(46))
    }

    // MARK: - 部分滚动区域不污染 scrollback

    func testPartialScrollRegionAtTopDoesNotPolluteScrollback() {
        let screen = TermScreen(cols: 10, rows: 5, maxScrollback: 10)
        // 先在区域外（第 5 行）写 footer，再把滚动区域设为 1..3；
        // "c\r\n" 的换行在区域底行触发 scrollUp。
        screen.feed("\u{1B}[5;1Hfooter")
        screen.feed("\u{1B}[1;3r")
        screen.feed("\u{1B}[1;1Ha\r\n")
        screen.feed("b\r\n")
        screen.feed("c\r\n")
        XCTAssertTrue(screen.scrollback.isEmpty, "top==0 但非全屏的滚动区域不得把滚出的行写入 scrollback")
        func rowText(_ i: Int) -> String {
            String(screen.lines[i].map { $0.ch }).trimmingCharacters(in: .whitespaces)
        }
        XCTAssertEqual(rowText(0), "b")
        XCTAssertEqual(rowText(1), "c")
        XCTAssertEqual(rowText(2), "", "区域底行滚出后应为空行")
        XCTAssertEqual(rowText(3), "")
        XCTAssertEqual(rowText(4), "footer", "滚动区域下方的行不得被区域滚动破坏")
    }

    func testFullScreenScrollStillFeedsScrollback() {
        let screen = TermScreen(cols: 10, rows: 3, maxScrollback: 10)
        for i in 1...3 { screen.feed("L\(i)\r\n") }
        XCTAssertEqual(screen.scrollback.count, 1)
        XCTAssertTrue(screen.fullText.contains("L1"))
    }

    // MARK: - OSC 被 ESC 打断

    func testOSCAbortedByEscapeStartsNewSequence() {
        let screen = TermScreen(cols: 20, rows: 5)
        // 未终止的 OSC 后直接出现 ESC [ 31 m：第二个 ESC 应开始新的 CSI 序列，
        // 而不是把 "[" 丢弃后把 "31m" 当普通文本打印。
        screen.feed("\u{1B}]52;c;QQQ\u{1B}[31mX")
        let cell = screen.lines[0][0]
        XCTAssertEqual(cell.ch, "X")
        XCTAssertEqual(cell.fgColor, .palette(1))
    }

    func testOSCAbortedByEscapeTwoCharSequence() {
        let screen = TermScreen(cols: 10, rows: 3)
        screen.feed("abc") // 光标停在第 3 列
        // 未终止 OSC 后 ESC 7：ESC 7 必须作为新序列的引导对被解析并保存光标 (3,0)。
        screen.feed("\u{1B}]0;untitled\u{1B}7")
        screen.feed("\u{1B}[2;9H")
        XCTAssertEqual(screen.cursorX, 8)
        XCTAssertEqual(screen.cursorY, 1)
        screen.feed("\u{1B}8") // ESC 8 恢复光标到 (3,0)
        XCTAssertEqual(screen.cursorX, 3)
        XCTAssertEqual(screen.cursorY, 0)
    }

    func testOSCStillTerminatedByBELAndST() {
        let screen = TermScreen(cols: 20, rows: 5)
        var received: [String] = []
        screen.onClipboardWrite = { received.append($0) }
        let b64 = Data("ok".utf8).base64EncodedString()
        screen.feed("\u{1B}]52;c;\(b64)\u{07}")
        screen.feed("\u{1B}]52;c;\(b64)\u{1B}\\")
        XCTAssertEqual(received, ["ok", "ok"])
    }

    // MARK: - SGR 7 反显渲染

    func testReverseVideoSwapsForegroundAndBackgroundWhenRendering() {
        let screen = TermScreen(cols: 10, rows: 2)
        screen.feed("\u{1B}[31;44mA")             // 前景红、背景蓝
        screen.feed("\u{1B}[0m\u{1B}[31;44;7mB")  // 同色 + 反显
        XCTAssertTrue(screen.lines[0][1].reverse)
        let view = MXTerminalView(paneID: UUID())
        let normal = view.resolvedColors(for: screen.lines[0][0])
        let reversed = view.resolvedColors(for: screen.lines[0][1])
        XCTAssertNotEqual(normal.fg, normal.bg)
        XCTAssertEqual(reversed.fg, normal.bg, "反显时前景应取原背景色")
        XCTAssertEqual(reversed.bg, normal.fg, "反显时背景应取原前景色")
    }

    func testReverseVideoUsesTerminalBackgroundForDefaultColors() {
        let view = MXTerminalView(paneID: UUID())
        view.screen.feed("A\u{1B}[7mB")
        let normal = view.resolvedColors(for: view.screen.lines[0][0])
        let reversed = view.resolvedColors(for: view.screen.lines[0][1])
        XCTAssertEqual(reversed.fg, MXTheme.palette.terminal)
        XCTAssertEqual(reversed.bg, normal.fg)
        XCTAssertNotEqual(reversed.fg, reversed.bg)
    }
}
