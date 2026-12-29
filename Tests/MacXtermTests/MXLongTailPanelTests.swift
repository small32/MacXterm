import AppKit
import XCTest
@testable import MacXterm

final class MXLongTailPanelTests: XCTestCase {

    private func mirrorField(_ subject: Any, _ label: String) -> Any? {
        Mirror(reflecting: subject).children.first { $0.label == label || $0.label == "$__lazy_storage_$_" + label }?.value
    }

    private func fireAction(of control: NSControl) {
        guard let action = control.action, let target = control.target else { return }
        _ = control.sendAction(action, to: target)
    }

    private func keyEvent(keyCode: UInt16, characters: String = "") -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
    }

    // MARK: - VNC 功能键 / 方向键映射

    @MainActor
    func testVNCFrameViewFunctionKeyMapping() throws {
        let view = MXVNCFrameView()
        let expected: [(UInt16, UInt32)] = [
            (122, 0xffbe), (120, 0xffbf), (99, 0xffc0), (118, 0xffc1),
            (96, 0xffc2), (97, 0xffc3), (98, 0xffc4), (100, 0xffc5),
            (101, 0xffc6), (109, 0xffc7), (103, 0xffc8), (111, 0xffc9),
            (123, 0xff51), (124, 0xff53), (125, 0xff54), (126, 0xff52), (117, 0xffff),
            (36, 0xff0d), (48, 0xff09), (51, 0xff08), (53, 0xff1b),
        ]
        for (keyCode, keysym) in expected {
            let event = try XCTUnwrap(keyEvent(keyCode: keyCode))
            XCTAssertEqual(view.keysym(for: event), keysym, "keyCode \(keyCode) 应映射为 keysym \(String(keysym, radix: 16))")
        }
        // 127–131 并非 F 键，旧实现会误映射为 F5–F9。
        for keyCode: UInt16 in 127...131 {
            let event = try XCTUnwrap(keyEvent(keyCode: keyCode))
            XCTAssertNil(view.keysym(for: event), "keyCode \(keyCode) 不应映射为功能键")
        }
    }

    @MainActor
    func testVNCFrameViewKeyDownTransmitsFunctionKeyPair() throws {
        let view = MXVNCFrameView()
        var received: [(UInt32, Bool)] = []
        view.onKey = { received.append(($0, $1)) }
        let event = try XCTUnwrap(keyEvent(keyCode: 109)) // F10
        view.keyDown(with: event)
        view.keyUp(with: event)
        XCTAssertEqual(received.map { $0.0 }, [0xffc7, 0xffc7])
        XCTAssertEqual(received.map { $0.1 }, [true, false])
    }

    // MARK: - 串口面板按钮状态

    @MainActor
    func testSerialDeviceSelectionRefreshesOpenButton() throws {
        let panel = MXSerialPanelController()
        guard let popup = mirrorField(panel, "devicePopup") as? NSPopUpButton else {
            return XCTFail("找不到设备下拉框")
        }
        XCTAssertNotNil(popup.target, "设备下拉框必须绑定选择刷新动作")
        XCTAssertNotNil(popup.action, "设备下拉框必须绑定选择刷新动作")
        if popup.numberOfItems == 1 { popup.addItem(withTitle: "模拟串口") }
        guard let loopback = mirrorField(panel, "loopbackCheck") as? NSButton,
              let openButton = mirrorField(panel, "openButton") as? NSButton else {
            return XCTFail("找不到回环确认或打开按钮")
        }
        // 先勾选回环确认（此时未选设备，打开按钮应保持禁用）。
        loopback.state = .on
        fireAction(of: loopback)
        XCTAssertFalse(openButton.isEnabled, "未选择设备时不应允许打开")
        // 再选择设备并触发下拉框动作，按钮必须立即刷新为可用。
        popup.selectItem(at: 1)
        fireAction(of: popup)
        XCTAssertTrue(openButton.isEnabled, "选择设备后应允许打开串口")
    }

    // MARK: - ZModem 取消状态

    @MainActor
    func testManualTransferCompletesWhenEngineOutputEnds() async throws {
        final class Engine: ZModemEngine, @unchecked Sendable {
            func writeFromPeer(_ data: Data) throws {}
            func readForPeer() throws -> Data? { nil }
            func cancel() {}
            func finish() throws -> [URL] { [] }
        }
        let panel = MXZModemPanelController()
        panel.makeEngine = { _ in Engine() }
        panel.selectDirection(send: false)
        let path = try XCTUnwrap(mirrorField(panel, "localField") as? NSTextField)
        let start = try XCTUnwrap(mirrorField(panel, "startButton") as? NSButton)
        let status = try XCTUnwrap(mirrorField(panel, "statusLabel") as? NSTextField)
        path.stringValue = FileManager.default.temporaryDirectory.path
        fireAction(of: start)
        await assertPTYEvent({ start.isEnabled && status.stringValue.hasPrefix("传输完成") })
    }

    @MainActor
    func testZModemCancelKeepsCancelledStatus() async throws {
        final class Engine: ZModemEngine, @unchecked Sendable {
            let stopped = DispatchSemaphore(value: 0)
            let finished = DispatchGroup()
            init() { finished.enter() }
            func writeFromPeer(_ data: Data) throws {}
            func readForPeer() throws -> Data? { _ = stopped.wait(timeout: .now() + 3); return nil }
            func cancel() { stopped.signal() }
            func finish() throws -> [URL] { finished.leave(); throw CancellationError() }
        }
        let engine = Engine()
        let panel = MXZModemPanelController()
        panel.makeEngine = { _ in engine }
        panel.selectDirection(send: false)

        guard let localField = mirrorField(panel, "localField") as? NSTextField,
              let startButton = mirrorField(panel, "startButton") as? NSButton,
              let cancelButton = mirrorField(panel, "cancelButton") as? NSButton,
              let statusLabel = mirrorField(panel, "statusLabel") as? NSTextField else {
            return XCTFail("ZModem 面板控件缺失")
        }
        localField.stringValue = FileManager.default.temporaryDirectory.path
        fireAction(of: startButton)
        XCTAssertTrue(cancelButton.isEnabled)
        fireAction(of: cancelButton)
        XCTAssertTrue(startButton.isEnabled)
        XCTAssertEqual(statusLabel.stringValue, "已取消传输")
        await assertPTYEvent({ engine.finished.wait(timeout: .now()) == .success })
        await Task.yield()
        XCTAssertEqual(statusLabel.stringValue, "已取消传输", "取消后状态被异步回调覆盖")
    }
}
