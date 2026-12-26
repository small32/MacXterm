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
}
