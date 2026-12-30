import AppKit
import XCTest
@testable import MacXterm

final class RDPCertificateAlertTests: XCTestCase {
    private let fingerprint = (0..<32).map { String(format: "%02x", $0) }.joined(separator: ":")

    @MainActor
    private func makeAlert(host: String, name: String?) -> NSAlert {
        _ = NSApplication.shared
        let info = RDPCertificateInfo(host: host, port: 3389, commonName: name,
                                      sha256Fingerprint: fingerprint, trusted: false,
                                      failureReason: "证书链未受系统信任")
        let alert = RDPCertificateAlert.makeAlert(for: info)
        alert.layout()
        return alert
    }

    @MainActor
    func testDefaultIsCancelAndSkipIsExplicit() async throws {
        let alert = makeAlert(host: "10.0.0.1", name: "demo")
        XCTAssertEqual(alert.alertStyle, .warning)
        XCTAssertEqual(alert.buttons.map(\.title), ["取消", "跳过并记住"])
        let cancel = try XCTUnwrap(alert.buttons.first)
        let skip = try XCTUnwrap(alert.buttons.last)
        XCTAssertTrue(alert.window.defaultButtonCell === cancel.cell)
        XCTAssertEqual(cancel.keyEquivalent, "\r")
        XCTAssertEqual(skip.keyEquivalent, "")
        XCTAssertTrue(skip.hasDestructiveAction)
        XCTAssertTrue(alert.informativeText.contains("证书链未受系统信任"))
        // 例外按指纹绑定：换证会重新提示，文案不得再宣称“不再提示/不再验证”。
        XCTAssertTrue(alert.informativeText.contains("重新提示"))
        XCTAssertTrue(alert.informativeText.contains("指纹一致"))
        XCTAssertFalse(alert.informativeText.contains("不再验证证书"))
        XCTAssertFalse(alert.informativeText.contains("也不会再提示"))
    }

    @MainActor
    func testOnlyExplicitSkipAcceptsModal() async throws {
        let application = NSApplication.shared
        if application.activationPolicy() == .prohibited {
            application.setActivationPolicy(.accessory)
            application.finishLaunching()
        }
        for action in ["取消", "跳过并记住", "\r", "\u{1b}"] {
            let alert = makeAlert(host: "10.0.0.1", name: "demo")
            alert.window.alphaValue = 0
            let input = Timer(timeInterval: 0.05, repeats: false) { _ in
                MainActor.assumeIsolated {
                    if let button = alert.buttons.first(where: { $0.title == action }) {
                        button.performClick(nil)
                    } else if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: alert.window.windowNumber,
                            context: nil, characters: action, charactersIgnoringModifiers: action,
                            isARepeat: false, keyCode: action == "\r" ? 36 : 53) {
                        NSApp.sendEvent(event)
                    }
                }
            }
            let timeout = Timer(timeInterval: 2, repeats: false) { _ in
                XCTFail("证书提示未响应")
                MainActor.assumeIsolated { NSApp.abortModal() }
            }
            RunLoop.main.add(input, forMode: .modalPanel)
            RunLoop.main.add(timeout, forMode: .modalPanel)
            defer { input.invalidate(); timeout.invalidate() }
            XCTAssertEqual(RDPCertificateAlert.runModal(alert), action == "跳过并记住")
        }
    }

    @MainActor
    func testAddressAndCompleteCopyableFingerprint() async throws {
        let alert = makeAlert(host: "::1", name: nil)
        let details = try XCTUnwrap(alert.accessoryView as? NSStackView)
        let fields = details.arrangedSubviews.compactMap { $0 as? NSTextField }.filter(\.isSelectable)
        XCTAssertEqual(fields.map(\.stringValue), ["[::1]:3389", "未提供", fingerprint])
        let hash = try XCTUnwrap(fields.last)
        XCTAssertFalse(hash.isEditable)
        XCTAssertGreaterThan(hash.frame.height, hash.font?.pointSize ?? 0)
        XCTAssertGreaterThanOrEqual(details.bounds.height, details.fittingSize.height)
    }

    @MainActor
    func testServerControlledNameCannotInsertLabels() async throws {
        let alert = makeAlert(host: "10.0.0.1", name: "demo\n\u{202e}SERVER\u{2028}CN")
        let details = try XCTUnwrap(alert.accessoryView as? NSStackView)
        let fields = details.arrangedSubviews.compactMap { $0 as? NSTextField }.filter(\.isSelectable)
        let name = try XCTUnwrap(fields.first { $0.stringValue.hasPrefix("demo") })
        XCTAssertFalse(name.stringValue.contains("\u{202e}"))
        XCTAssertNil(name.stringValue.rangeOfCharacter(from: .newlines))
        XCTAssertTrue(fields.contains { $0.stringValue == "10.0.0.1:3389" })
    }
}
