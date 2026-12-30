import XCTest
import AppKit
import CoreGraphics
@testable import MacXterm

/// UI 输入路径回归：滚轮指针坐标、⌘ 快捷键字符漏发、会话树负坐标误选。
final class MXUIInputRegressionTests: XCTestCase {

    private func charWidth() -> CGFloat {
        max(("M" as NSString).size(withAttributes: [.font: MXTheme.terminalFont]).width, 1)
    }

    /// CGEvent 合成滚轮事件：NSEvent 没有公开的滚轮构造器，
    /// deltaAxis1（字段 11，kCGScrollWheelEventDeltaAxis1）对应 NSEvent.deltaY。
    private func scrollEvent(deltaY: CGFloat, location: NSPoint) -> NSEvent? {
        guard let cg = CGEvent(source: nil) else { return nil }
        cg.type = .scrollWheel
        cg.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(deltaY))
        cg.location = CGPoint(x: location.x, y: location.y)
        return NSEvent(cgEvent: cg)
    }

    private func keyEvent(keyCode: UInt16, characters: String, command: Bool) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero,
                         modifierFlags: command ? .command : [], timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
    }

    private func mouseEvent(_ type: NSEvent.EventType, location: NSPoint, clickCount: Int) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                           windowNumber: 0, context: nil, eventNumber: 0,
                           clickCount: clickCount, pressure: 1)
    }

    // MARK: - 滚轮坐标取指针位置

    func testScrollWheelEncodesPointerPositionNotCursor() throws {
        let view = MXTerminalView(paneID: UUID())
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        view.layout()
        view.screen.feed("\u{1B}[?1000h\u{1B}[?1006h")
        view.screen.feed("\u{1B}[3;1H")
        var outputs: [String] = []
        view.onInput = { outputs.append(String(decoding: $0, as: UTF8.self)) }

        guard let event = scrollEvent(deltaY: 1, location: NSPoint(x: 40, y: 60)) else {
            XCTFail("无法合成滚轮事件")
            return
        }
        let point = view.convert(event.locationInWindow, from: nil)
        let expectedCol = max(0, min(view.screen.cols - 1, Int(point.x / charWidth())))
        let expectedRow = max(0, min(view.screen.rows - 1, Int(point.y / MXMetrics.terminalRowHeight)))
        XCTAssertNotEqual(expectedCol, view.screen.cursorX, "测试前提：指针列与光标列必须不同")
        XCTAssertNotEqual(expectedRow, view.screen.cursorY, "测试前提：指针行与光标行必须不同")

        view.scrollWheel(with: event)
        XCTAssertEqual(outputs, ["\u{1B}[<64;\(expectedCol + 1);\(expectedRow + 1)M"])
    }

    func testScrollWheelStillIgnoredWhenMouseTrackingOff() throws {
        let view = MXTerminalView(paneID: UUID())
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        view.layout()
        var outputs: [String] = []
        view.onInput = { outputs.append(String(decoding: $0, as: UTF8.self)) }
        guard let event = scrollEvent(deltaY: 1, location: NSPoint(x: 10, y: 10)) else {
            XCTFail("无法合成滚轮事件")
            return
        }
        view.scrollWheel(with: event)
        XCTAssertTrue(outputs.isEmpty, "未开启鼠标跟踪时不应向 PTY 写入任何内容")
    }

    // MARK: - ⌘ 快捷键不向终端漏发字符

    func testCommandShortcutsDoNotLeakCharactersToTerminal() throws {
        let view = MXTerminalView(paneID: UUID())
        var outputs: [String] = []
        view.onInput = { outputs.append(String(decoding: $0, as: UTF8.self)) }

        // 未实现的 ⌘ 快捷键（⌘A、⌘F）必须被消费，不得把裸字符送进 PTY。
        for (keyCode, characters) in [(UInt16(0), "a"), (UInt16(3), "f")] {
            guard let event = keyEvent(keyCode: keyCode, characters: characters, command: true) else {
                XCTFail("无法合成按键事件")
                return
            }
            view.keyDown(with: event)
        }
        XCTAssertTrue(outputs.isEmpty, "⌘ 修饰键的字符不得漏发：\(outputs)")

        // 无修饰键的字符仍照常输入。
        guard let plain = keyEvent(keyCode: 7, characters: "x", command: false) else {
            XCTFail("无法合成按键事件")
            return
        }
        view.keyDown(with: plain)
        XCTAssertEqual(outputs, ["x"])
    }

    // MARK: - 会话树负坐标不误选

    func testTreeClickAboveFirstRowSelectsNothing() throws {
        let tree = MXSessionTreeView(frame: NSRect(x: 0, y: 0, width: 204, height: 60))
        let session = Session(path: SessionPath(["A"]), name: "A", kind: .ssh,
                              conn: ConnectionParams(host: "10.0.0.1", port: 22, user: "user"))
        tree.reload(sessions: [session])
        var selected: Session?
        var activated: Session?
        tree.onSelectSession = { selected = $0 }
        tree.onActivateSession = { activated = $0 }

        // flipped 视图里首行上方的负 y：旧行为 Int() 截断成第 0 行而误选。
        guard let above = mouseEvent(.leftMouseDown, location: NSPoint(x: 60, y: -5), clickCount: 1) else {
            XCTFail("无法合成鼠标事件")
            return
        }
        tree.mouseDown(with: above)
        XCTAssertNil(selected, "首行上方点击不得选中任何会话")
        guard let aboveDouble = mouseEvent(.leftMouseDown, location: NSPoint(x: 60, y: -5), clickCount: 2) else {
            XCTFail("无法合成鼠标事件")
            return
        }
        tree.mouseUp(with: aboveDouble)
        XCTAssertNil(activated, "首行上方双击不得激活会话")

        // 首行正常点击仍选中、双击仍激活。
        guard let hit = mouseEvent(.leftMouseDown, location: NSPoint(x: 60, y: 2), clickCount: 1) else {
            XCTFail("无法合成鼠标事件")
            return
        }
        tree.mouseDown(with: hit)
        XCTAssertEqual(selected?.name, "A")
        guard let hitDouble = mouseEvent(.leftMouseDown, location: NSPoint(x: 60, y: 2), clickCount: 2) else {
            XCTFail("无法合成鼠标事件")
            return
        }
        tree.mouseUp(with: hitDouble)
        XCTAssertEqual(activated?.name, "A")
    }
}
