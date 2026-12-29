import XCTest
@testable import MacXterm

final class TermScreenTests: XCTestCase {
    func testPlainText() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("hello\r\nworld")
        XCTAssertTrue(screen.plainText.contains("hello"))
        XCTAssertTrue(screen.plainText.contains("world"))
    }

    func testCursorMovement() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("abc")
        XCTAssertEqual(screen.cursorX, 3)
        screen.feed("\u{1B}[2D") // CSI 2D 左移两格
        XCTAssertEqual(screen.cursorX, 1)
        screen.feed("X")
        let firstLine = screen.plainText.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        XCTAssertTrue(firstLine.contains("aXc"))
    }

    func testCursorPositionPreservesOmittedParameters() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("\u{1B}[;5H")
        XCTAssertEqual(screen.cursorY, 0)
        XCTAssertEqual(screen.cursorX, 4)
        screen.feed("\u{1B}[3;f")
        XCTAssertEqual(screen.cursorY, 2)
        XCTAssertEqual(screen.cursorX, 0)
        screen.feed("\u{1B}[;H")
        XCTAssertEqual(screen.cursorY, 0)
        XCTAssertEqual(screen.cursorX, 0)
    }

    func testClearScreen() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("hello")
        screen.feed("\u{1B}[2J")
        XCTAssertFalse(screen.plainText.contains("hello"))
    }

    func testColorParsing() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("\u{1B}[31mRED\u{1B}[0m")
        let cell = screen.lines[0][0]
        XCTAssertEqual(cell.ch, "R")
        XCTAssertEqual(cell.fg, 1) // 红色
    }

    func testResizeKeepsContent() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("hello")
        screen.resize(cols: 10, rows: 3)
        XCTAssertEqual(screen.cols, 10)
        XCTAssertEqual(screen.rows, 3)
        XCTAssertTrue(screen.plainText.contains("hello"))
    }

    // MARK: - 256 色与真彩色

    func testSGR256ColorPalette() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("\u{1B}[38;5;196mA\u{1B}[48;5;21mB\u{1B}[38;5;3mC")
        XCTAssertEqual(screen.lines[0][0].fgColor, .palette(196))
        XCTAssertEqual(screen.lines[0][0].fg, 16) // 超出 16 色的索引仍为默认兼容字段
        XCTAssertEqual(screen.lines[0][1].bgColor, .palette(21))
        XCTAssertEqual(screen.lines[0][2].fgColor, .palette(3))
        XCTAssertEqual(screen.lines[0][2].fg, 3)
    }

    func testSGRTrueColor() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("\u{1B}[38;2;12;34;56mA\u{1B}[48;2;200;100;50mB\u{1B}[39;49mC")
        XCTAssertEqual(screen.lines[0][0].fgColor, .rgb(12, 34, 56))
        XCTAssertEqual(screen.lines[0][0].fg, 16)
        XCTAssertEqual(screen.lines[0][1].bgColor, .rgb(200, 100, 50))
        XCTAssertEqual(screen.lines[0][2].fgColor, .default)
        XCTAssertEqual(screen.lines[0][2].bgColor, .default)
    }

    func testSGRColonTrueColorAnd256() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("\u{1B}[38:2::10:20:30mA\u{1B}[48:5:99mB\u{1B}[0mC")
        XCTAssertEqual(screen.lines[0][0].fgColor, .rgb(10, 20, 30))
        XCTAssertEqual(screen.lines[0][1].bgColor, .palette(99))
        XCTAssertEqual(screen.lines[0][2].fgColor, .default)
        XCTAssertEqual(screen.lines[0][2].bgColor, .default)
    }

    func testSGRBoldColorAttributes() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("\u{1B}[1;4;7;31mA\u{1B}[0mB")
        let a = screen.lines[0][0]
        XCTAssertTrue(a.bold)
        XCTAssertTrue(a.underline)
        XCTAssertTrue(a.reverse)
        XCTAssertEqual(a.fgColor, .palette(9)) // 粗体 + 31 映射亮红
        let b = screen.lines[0][1]
        XCTAssertFalse(b.bold)
        XCTAssertFalse(b.underline)
        XCTAssertFalse(b.reverse)
        XCTAssertEqual(b.fgColor, .default)
    }

    // MARK: - scrollback

    func testScrollbackKeepsScrolledLines() {
        let screen = TermScreen(cols: 10, rows: 3, maxScrollback: 10)
        for i in 1...5 { screen.feed("line\(i)\r\n") }
        XCTAssertEqual(screen.scrollback.count, 3)
        XCTAssertTrue(screen.fullText.contains("line1"))
        XCTAssertTrue(screen.fullText.contains("line2"))
        XCTAssertTrue(screen.plainText.contains("line4") || screen.plainText.contains("line5"))
    }

    func testScrollbackMaxLimit() {
        let screen = TermScreen(cols: 10, rows: 2, maxScrollback: 3)
        for i in 0..<10 { screen.feed("X\(i)\r\n") }
        XCTAssertEqual(screen.scrollback.count, 3)
        let joined = screen.fullText
        // 只保留最后滚出的 3 行（X6/X7/X8），更早的已丢弃；当前屏是 X9 与空行
        XCTAssertFalse(joined.contains("X0"))
        XCTAssertTrue(joined.contains("X7"))
        XCTAssertTrue(joined.contains("X8"))
    }

    func testClearScrollbackWithED3() {
        let screen = TermScreen(cols: 10, rows: 2)
        for i in 1...4 { screen.feed("X\(i)\r\n") }
        XCTAssertFalse(screen.scrollback.isEmpty)
        screen.feed("\u{1B}[3J")
        XCTAssertTrue(screen.scrollback.isEmpty)
    }

    func testClearDisplayDoesNotClearScrollback() {
        let screen = TermScreen(cols: 10, rows: 2)
        for i in 1...4 { screen.feed("Y\(i)\r\n") }
        let before = screen.scrollback.count
        screen.feed("\u{1B}[2J")
        XCTAssertEqual(screen.scrollback.count, before)
    }

    // MARK: - 备用屏

    func testAlternateScreenRestoresMain() {
        let screen = TermScreen(cols: 10, rows: 3)
        screen.feed("main\r\n")
        let mainText = screen.plainText
        screen.feed("\u{1B}[?1049h")
        XCTAssertTrue(screen.isAlternateScreen)
        XCTAssertFalse(screen.plainText.contains("main"))
        screen.feed("alt")
        XCTAssertTrue(screen.plainText.contains("alt"))
        screen.feed("\u{1B}[?1049l")
        XCTAssertFalse(screen.isAlternateScreen)
        XCTAssertTrue(screen.plainText.contains("main"))
        XCTAssertFalse(screen.plainText.contains("alt"))
        _ = mainText
    }

    func testAlternateScreenDoesNotPolluteScrollback() {
        let screen = TermScreen(cols: 10, rows: 2)
        for i in 1...3 { screen.feed("M\(i)\r\n") }
        let before = screen.scrollback.count
        screen.feed("\u{1B}[?1049h")
        for i in 1...10 { screen.feed("A\(i)\r\n") }
        XCTAssertEqual(screen.scrollback.count, before)
        screen.feed("\u{1B}[?1049l")
        XCTAssertTrue(screen.plainText.contains("M3"))
    }

    // MARK: - 滚动区域与行列编辑

    func testScrollRegionKeepsHeaderAndFooter() {
        let screen = TermScreen(cols: 10, rows: 5)
        // 固定第 1 行与第 5 行，滚动区域为 2..4
        screen.feed("\u{1B}[2;4r")
        screen.feed("\u{1B}[2;1H")
        screen.feed("a\r\n")
        screen.feed("b\r\n")
        screen.feed("c\r\n")
        screen.feed("d")
        func rowText(_ i: Int) -> String {
            String(screen.lines[i].map { $0.ch }).trimmingCharacters(in: .whitespaces)
        }
        // 滚动区域（2..4 行）内 a 被滚出，b/c/d 下移；区域外的第 1、5 行未受影响
        XCTAssertEqual(rowText(0), "")
        XCTAssertEqual(rowText(1), "b")
        XCTAssertEqual(rowText(2), "c")
        XCTAssertEqual(rowText(3), "d")
        XCTAssertEqual(rowText(4), "")
    }

    func testInsertDeleteCharacters() {
        let screen = TermScreen(cols: 10, rows: 2)
        screen.feed("hello")
        screen.feed("\u{1B}[1G")   // 回到第 1 列
        screen.feed("\u{1B}[1P")   // 删除 1 个字符
        XCTAssertTrue(screen.plainText.contains("ello"))
        screen.feed("\u{1B}[2@")   // 插入 2 个空位
        XCTAssertFalse(screen.plainText.contains("hello"))
        screen.feed("X")
        XCTAssertTrue(screen.plainText.hasPrefix("X"))
    }

    func testCursorVisibility() {
        let screen = TermScreen(cols: 10, rows: 2)
        XCTAssertTrue(screen.cursorVisible)
        screen.feed("\u{1B}[?25l")
        XCTAssertFalse(screen.cursorVisible)
        screen.feed("\u{1B}[?25h")
        XCTAssertTrue(screen.cursorVisible)
    }

    func testEraseLineModes() {
        let screen = TermScreen(cols: 10, rows: 2)
        screen.feed("abcdef")
        screen.feed("\u{1B}[3G")      // 光标到第 3 列
        screen.feed("\u{1B}[1K")      // 擦除到行首（含光标处）
        XCTAssertTrue(screen.plainText.contains("   def"))
        screen.feed("\u{1B}[0K")      // 擦除到行尾
        XCTAssertEqual(screen.plainText.trimmingCharacters(in: .whitespacesAndNewlines), "")
    }

    // MARK: - 鼠标模式与编码

    func testMouseModesParsing() {
        let screen = TermScreen(cols: 20, rows: 5)
        XCTAssertEqual(screen.mouseTracking, .off)
        screen.feed("\u{1B}[?1000h")
        XCTAssertEqual(screen.mouseTracking, .click)
        screen.feed("\u{1B}[?1002h")
        XCTAssertEqual(screen.mouseTracking, .drag)
        screen.feed("\u{1B}[?1003h")
        XCTAssertEqual(screen.mouseTracking, .any)
        screen.feed("\u{1B}[?1003l")
        XCTAssertEqual(screen.mouseTracking, .off)
        screen.feed("\u{1B}[?1000;1006h")
        XCTAssertEqual(screen.mouseTracking, .click)
        XCTAssertTrue(screen.sgrMouseMode)
        screen.feed("\u{1B}[?1000;1006l")
        XCTAssertEqual(screen.mouseTracking, .off)
        XCTAssertFalse(screen.sgrMouseMode)
    }

    func testMouseEncodingSGR() {
        let screen = TermScreen(cols: 80, rows: 24)
        XCTAssertNil(screen.encodeMouseEvent(TermMouseEvent(kind: .press, button: .left, col: 0, row: 0)))
        screen.feed("\u{1B}[?1000;1006h")
        let press = screen.encodeMouseEvent(TermMouseEvent(kind: .press, button: .left, col: 9, row: 4))
        XCTAssertEqual(press, "\u{1B}[<0;10;5M")
        let release = screen.encodeMouseEvent(TermMouseEvent(kind: .release, button: .left, col: 9, row: 4))
        XCTAssertEqual(release, "\u{1B}[<0;10;5m")
        let wheel = screen.encodeMouseEvent(TermMouseEvent(kind: .wheelUp, button: .none, col: 3, row: 2))
        XCTAssertEqual(wheel, "\u{1B}[<64;4;3M")
        // click 模式下移动不报告
        XCTAssertNil(screen.encodeMouseEvent(TermMouseEvent(kind: .move, button: .left, col: 1, row: 1)))
        screen.feed("\u{1B}[?1003h\u{1B}[?1006h")
        let move = screen.encodeMouseEvent(TermMouseEvent(kind: .move, button: .left, col: 5, row: 5))
        XCTAssertEqual(move, "\u{1B}[<32;6;6M")
        // 修饰键
        let ctrlClick = screen.encodeMouseEvent(TermMouseEvent(kind: .press, button: .right, col: 0, row: 0, control: true))
        XCTAssertEqual(ctrlClick, "\u{1B}[<18;1;1M")
    }

    func testMouseEncodingX10Legacy() {
        let screen = TermScreen(cols: 80, rows: 24)
        screen.feed("\u{1B}[?1000h")
        let press = screen.encodeMouseEvent(TermMouseEvent(kind: .press, button: .left, col: 2, row: 3))
        // 左键按下：0+32=空格；列 2 → 3+32=#；行 3 → 4+32=$
        XCTAssertEqual(press, "\u{1B}[M #$")
    }

    // MARK: - OSC 52 剪贴板

    func testOSC52ClipboardWrite() {
        let screen = TermScreen(cols: 20, rows: 5)
        var received: String?
        screen.onClipboardWrite = { received = $0 }
        let b64 = Data("hello-clip".utf8).base64EncodedString()
        screen.feed("\u{1B}]52;c;\(b64)\u{07}")
        XCTAssertEqual(received, "hello-clip")
        received = nil
        screen.feed("\u{1B}]52;c;\(b64)\u{1B}\\")
        XCTAssertEqual(received, "hello-clip")
        received = nil
        screen.feed("\u{1B}]52;c;?\u{07}")
        XCTAssertNil(received)
    }

    // MARK: - 其他

    func testReverseIndexScrollsUpAtTop() {
        let screen = TermScreen(cols: 10, rows: 3)
        screen.feed("1\r\n2\r\n3")
        screen.feed("\u{1B}[1;1H\u{1B}M") // 顶部反向索引：向下插入一行，1/2 下移，3 被挤出
        let a = String(screen.lines[0].map { $0.ch }).trimmingCharacters(in: .whitespaces)
        let b = String(screen.lines[1].map { $0.ch }).trimmingCharacters(in: .whitespaces)
        let c = String(screen.lines[2].map { $0.ch }).trimmingCharacters(in: .whitespaces)
        XCTAssertEqual(a, "")
        XCTAssertEqual(b, "1")
        XCTAssertEqual(c, "2")
    }

    func testResizeDuringAlternateScreenPreservesMain() {
        let screen = TermScreen(cols: 20, rows: 5)
        screen.feed("main-line\r\n")
        screen.feed("\u{1B}[?1049h")
        screen.feed("alt-text")
        screen.resize(cols: 30, rows: 8)
        XCTAssertTrue(screen.isAlternateScreen)
        XCTAssertTrue(screen.plainText.contains("alt-text"))
        screen.feed("\u{1B}[?1049l")
        XCTAssertFalse(screen.isAlternateScreen)
        XCTAssertTrue(screen.plainText.contains("main-line"))
        XCTAssertEqual(screen.cols, 30)
        XCTAssertEqual(screen.lines.count, 8)
        // 恢复后继续写入不越界
        screen.feed("more")
        XCTAssertTrue(screen.plainText.contains("more") || screen.plainText.contains("main-line"))
    }
}
