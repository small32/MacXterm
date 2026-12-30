import AppKit
import Foundation
import XCTest
@testable import MacXterm

private let zltZFIN = Data("**".utf8) + Data([0x18, 0x42]) + Data("0800000000022d".utf8) + Data([0x0D, 0x8A])
private let zltOO = Data("OO".utf8)
private let zltPrompt = Data("small32@host transfer % ".utf8)

/// 入站终止帧扫描器与出站尾帧闸门的纯状态机测试。
final class ZModemTailPolicyTests: XCTestCase {
    func testInboundScannerDetectsRealZFINAcrossEveryChunkingAndMirrorsSuffixOnly() {
        let full = zltZFIN + zltOO + zltPrompt
        for split in 0...full.count {
            for pieces in [[full.prefix(split), full.dropFirst(split)]] + [[full.prefix(1), full.dropFirst(1).prefix(1), full.dropFirst(2)]] {
                var scanner = ZModemInboundTerminationScanner()
                var forwarded = Data()
                var mirrored = Data()
                var terminations = 0
                for piece in pieces where !piece.isEmpty {
                    let result = scanner.consume(Data(piece))
                    forwarded.append(result.forward)
                    mirrored.append(result.after)
                    if result.newlyTerminated { terminations += 1 }
                }
                XCTAssertEqual(forwarded, full, "引擎必须收到全部入站字节（含 ZFIN 后的 OO）")
                XCTAssertEqual(mirrored, zltOO + zltPrompt, "只镜像 ZFIN 帧尾之后的字节供终端回放")
                XCTAssertEqual(terminations, 1)
            }
        }
    }

    func testInboundScannerIgnoresBareHexAndPlainText() {
        for plain in [Data("**0800000000022d\r\n".utf8), Data("**ZFIN OO normal shell output\r\n".utf8), Data("ls **/*.swift\r\n".utf8)] {
            var scanner = ZModemInboundTerminationScanner()
            let one = scanner.consume(plain)
            XCTAssertEqual(one.forward, plain)
            XCTAssertFalse(one.newlyTerminated)
            XCTAssertTrue(one.after.isEmpty)
        }
    }

    func testOutboundReceiveGateForwardsSingleZFINReplyOnly() {
        var gate = ZModemOutboundTailGate(direction: .receive)
        let handshake = Data("**".utf8) + Data([0x18, 0x42]) + Data("01000000023be50".utf8) + Data([0x0D, 0x8A, 0x11])
        XCTAssertEqual(gate.consume(handshake), handshake, "对端结束前必须原样放行握手/数据")
        gate.markPeerDone()
        let burst = zltZFIN + zltZFIN + zltZFIN + zltOO + Data(repeating: 0x18, count: 10)
        var forwarded = Data()
        for byte in burst { forwarded.append(gate.consume(Data([byte]))) }
        XCTAssertEqual(forwarded, zltZFIN, "只放行第一个完整 ZFIN 应答")
        XCTAssertTrue(gate.closed)
        XCTAssertEqual(gate.consume(zltZFIN + zltOO), Data())
        // 整块到达时也只输出第一个帧。
        var combined = ZModemOutboundTailGate(direction: .receive)
        combined.markPeerDone()
        XCTAssertEqual(combined.consume(zltZFIN + zltZFIN + zltOO), zltZFIN)
        // 无完整帧的异常残片全部丢弃，绝不漏进 tty。
        var noisy = ZModemOutboundTailGate(direction: .receive)
        noisy.markPeerDone()
        XCTAssertEqual(noisy.consume(Data(repeating: 0x41, count: 80)), Data())
        XCTAssertTrue(noisy.closed)
    }

    func testOutboundReceiveGateDropsEveryPrefixBeforeFirstZFIN() {
        let cases: [(String, Data)] = [
            ("OO", Data("OO".utf8)),
            ("CRLF", Data([0x0D, 0x0A])),
            ("CAN", Data(repeating: 0x18, count: 10)),
            ("半帧", Data("**".utf8) + Data([0x18, 0x42, 0x30, 0x38, 0x30])),
            ("裸hex", Data("**0800000000022d".utf8)),
            ("纯噪声", Data(repeating: 0x41, count: 5)),
        ]
        for (name, prefix) in cases {
            for suffix in [zltZFIN, zltZFIN + zltZFIN + zltOO] {
                var gate = ZModemOutboundTailGate(direction: .receive)
                gate.markPeerDone()
                let burst = prefix + suffix
                var output = Data()
                for byte in burst { output.append(gate.consume(Data([byte]))) }
                XCTAssertEqual(output, zltZFIN, "接收闸门遇到前缀 \(name) 时只能放行首个完整 ZFIN 帧")
                XCTAssertTrue(gate.closed)
                XCTAssertEqual(gate.consume(zltZFIN + zltOO), Data(), "关闭后不得再泄漏尾帧")
            }
        }
        // 完整前缀 + ZFIN 一次到达也仅返回帧本身。
        var combined = ZModemOutboundTailGate(direction: .receive)
        combined.markPeerDone()
        XCTAssertEqual(combined.consume(Data("OO".utf8) + zltZFIN + zltOO), zltZFIN)
    }

    func testOutboundSendGateForwardsSingleOverAndOutOnly() {
        var gate = ZModemOutboundTailGate(direction: .send)
        let data = Data("binary file payload OO inside ZDATA".utf8)
        XCTAssertEqual(gate.consume(data), data, "对端 ZFIN 前不改动数据/握手")
        gate.markPeerDone()
        let burst = zltZFIN + zltOO + zltOO + Data(repeating: 0x18, count: 10)
        var forwarded = Data()
        for byte in burst { forwarded.append(gate.consume(Data([byte]))) }
        XCTAssertEqual(forwarded, zltOO, "只放行第一个 OO，丢弃重复 OO 与前置尾帧")
        XCTAssertTrue(gate.closed)
        XCTAssertEqual(gate.consume(zltOO), Data())
        var combined = ZModemOutboundTailGate(direction: .send)
        combined.markPeerDone()
        XCTAssertEqual(combined.consume(zltOO + zltOO + zltZFIN), zltOO)
        var noisy = ZModemOutboundTailGate(direction: .send)
        noisy.markPeerDone()
        XCTAssertEqual(noisy.consume(Data(repeating: 0x41, count: 80)), Data())
        XCTAssertTrue(noisy.closed)
    }
}

/// 真实本地 PTY + 生产 `MXTerminalView` + 真实 lrzsz 的自动接管回归：
/// 校验写到 PTY 主端（shell stdin）的字节、shell 提示符恢复与真实 zsh 历史。
final class ZModemLocalTerminalTests: XCTestCase {
    private struct Setup {
        let root: URL
        let binDir: URL
        let payload: URL
        let receivedDir: URL
        let wrapper: URL
        let history: URL
        var historyText: String { (try? String(contentsOf: history, encoding: .utf8)) ?? "" }
    }

    private func makeSetup(tag: String, payloadBytes: Int) throws -> Setup {
        guard let bin = ProcessInfo.processInfo.environment["LRZSZ_TEST_BIN"], !bin.isEmpty,
              FileManager.default.isExecutableFile(atPath: bin + "/sz"),
              FileManager.default.isExecutableFile(atPath: bin + "/rz") else {
            throw XCTSkip("设置 LRZSZ_TEST_BIN 后运行真实 lrzsz 自动接管测试")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("MacXtermZModemTTY-\(tag)-" + UUID().uuidString)
        for dir in ["home", "transfer", "received", "sent"] {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent("home").path)
        let payload = root.appendingPathComponent("transfer/payload.bin")
        // 刻意包含非 UTF-8 字节，确保原始二进制通道被使用。
        try Data((0..<payloadBytes).map { UInt8(truncatingIfNeeded: ($0 &* 31) &+ 7) }).write(to: payload)
        let wrapper = root.appendingPathComponent("zsh-isolated")
        let history = root.appendingPathComponent("home/.zsh_history")
        try """
        #!/bin/sh
        export HOME='\(root.appendingPathComponent("home").path)'
        export ZDOTDIR="$HOME"
        export HISTFILE='\(history.path)'
        export HISTSIZE=1000
        export SAVEHIST=1000
        exec /bin/zsh -i
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        return Setup(root: root, binDir: URL(fileURLWithPath: bin), payload: payload,
                     receivedDir: root.appendingPathComponent("received"), wrapper: wrapper, history: history)
    }

    @MainActor
    private func waitUntil(_ timeout: TimeInterval = 12, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// 提示符必须以用户可见的方式恢复（`TermScreen.fullText` 末尾是 `%`/`#`/`$`），不能等到用户按键才出现。
    @MainActor
    private func promptVisible(_ view: MXTerminalView) -> Bool {
        let text = view.screen.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasSuffix("%") || text.hasSuffix("#") || text.hasSuffix("$")
    }

    @MainActor
    private func countOccurrences(of needle: Data, in haystack: Data) -> Int {
        guard !needle.isEmpty, haystack.count >= needle.count else { return 0 }
        var count = 0
        var index = haystack.startIndex
        while index <= haystack.index(haystack.endIndex, offsetBy: -needle.count) {
            if haystack[index..<haystack.index(index, offsetBy: needle.count)] == needle {
                count += 1
                index = haystack.index(index, offsetBy: needle.count)
            } else {
                index = haystack.index(after: index)
            }
        }
        return count
    }

    @MainActor
    private func runCommand(_ command: String, view: MXTerminalView, pty: PtySession,
                            typed: inout [String], markTyping: (Bool) -> Void) {
        typed.append(command)
        markTyping(true)
        view.onInput?(Data((command + "\n").utf8))
        markTyping(false)
    }

    @MainActor
    func testRealLocalPtyReceiveKeepsShellPromptAndHistoryClean() async throws {
        let setup = try makeSetup(tag: "recv", payloadBytes: 3 * 1024 * 1024)
        defer { try? FileManager.default.removeItem(at: setup.root) }
        let fm = FileManager.default
        let pty = PtySession()
        let view = MXTerminalView(paneID: UUID())
        view.zModemConfiguration.receiveDirectory = { setup.receivedDir }
        var engineEnvironment = ProcessInfo.processInfo.environment
        engineEnvironment["MACXTERM_LRZSZ_BIN"] = setup.binDir.path
        view.zModemConfiguration.makeEngine = { try ZModemTransfer($0, environment: engineEnvironment) }

        var engineOutput = Data()
        var engineOutputAfterCompletion = Data()
        var completionSeen = false
        var typing = false
        view.onZModemStatus = { text in
            if text.contains("正在") { completionSeen = false }
            if text.contains("完成") && !text.contains("正在") { completionSeen = true }
        }
        view.onInput = { data in
            if !typing {
                if completionSeen { engineOutputAfterCompletion.append(data) } else { engineOutput.append(data) }
            }
            pty.write(data: data)
        }
        pty.onOutput = { data in
            DispatchQueue.main.async { view.feed(data) }
        }
        XCTAssertTrue(pty.start(command: setup.wrapper.path))
        defer { pty.terminate() }
        let ready = await waitUntil(6) { view.screen.fullText.contains("MacXterm") || view.screen.fullText.contains("%") }
        XCTAssertTrue(ready, "隔离 zsh 应启动并显示提示符")
        try await Task.sleep(nanoseconds: 200_000_000)

        var typed: [String] = []
        let command = "cd \(setup.root.appendingPathComponent("transfer").path) && \(setup.binDir.path)/sz payload.bin"
        runCommand(command, view: view, pty: pty, typed: &typed) { typing = $0 }
        let target = setup.receivedDir.appendingPathComponent("payload.bin")
        let received = await waitUntil(15) {
            fm.fileExists(atPath: target.path)
                && (try? Data(contentsOf: target)) == (try? Data(contentsOf: setup.payload))
                && view.zModemStatusText?.contains("完成") == true
                && !view.isZModemTransferActive
        }
        XCTAssertTrue(received, "真实接收应完成 status=\(view.zModemStatusText ?? "nil")")
        let receivePrompt = await waitUntil(3) { self.promptVisible(view) }
        XCTAssertTrue(receivePrompt, "传输完成后应自动恢复可见提示符: \(view.screen.fullText.debugDescription)")
        XCTAssertFalse(view.screen.fullText.contains("no matches found"))
        // 同一 shell 会话连续第二次接收：验证尾帧闸门/扫描器/提示符回放在新会话前已重置。
        let secondSource = setup.root.appendingPathComponent("transfer/second.bin")
        try Data((0..<180_000).map { UInt8(truncatingIfNeeded: ($0 &* 13) &+ 5) }).write(to: secondSource)
        let secondCommand = "cd \(setup.root.appendingPathComponent("transfer").path) && \(setup.binDir.path)/sz second.bin"
        runCommand(secondCommand, view: view, pty: pty, typed: &typed) { typing = $0 }
        let secondTarget = setup.receivedDir.appendingPathComponent("second.bin")
        let secondReceived = await waitUntil(15) {
            fm.fileExists(atPath: secondTarget.path)
                && (try? Data(contentsOf: secondTarget)) == (try? Data(contentsOf: secondSource))
                && view.zModemStatusText?.contains("完成") == true
                && !view.isZModemTransferActive
        }
        XCTAssertTrue(secondReceived, "第二次接收应完成 status=\(view.zModemStatusText ?? "nil")")
        let secondPrompt = await waitUntil(3) { self.promptVisible(view) }
        XCTAssertTrue(secondPrompt, "第二次接收后应恢复可见提示符: \(view.screen.fullText.debugDescription)")
        // 与用户真实路径一致：键入命令、执行、输出标记，再退出让 zsh 落盘历史。
        let outputCommand = "printf 'ZDM_REC_%s_OK\\n' AFTER"
        runCommand(outputCommand, view: view, pty: pty, typed: &typed) { typing = $0 }
        let receiveMarker = await waitUntil(4) { view.screen.fullText.contains("ZDM_REC_AFTER_OK") }
        XCTAssertTrue(receiveMarker, "后续命令应正常执行")
        XCTAssertFalse(view.screen.fullText.contains("no matches found"), "shell 不应收到控制字节前缀")
        runCommand("exit", view: view, pty: pty, typed: &typed) { typing = $0 }
        _ = await waitUntil(5) { !pty.isRunning }
        try? await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertTrue(fm.fileExists(atPath: setup.history.path), "zsh 应已写出历史文件")
        XCTAssertEqual(setup.historyText, (typed + [""]).joined(separator: "\n"), "历史必须只包含真实输入命令")
        XCTAssertFalse(setup.historyText.contains("**0800"), "历史不应包含协议尾包")
        XCTAssertTrue(engineOutputAfterCompletion.isEmpty, "完成后的迟到引擎输出不得再写入 PTY")
        XCTAssertEqual(countOccurrences(of: zltZFIN, in: engineOutput), 2, "每次接收只应向对端发送一个 ZFIN 应答")
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: setup.payload))
    }

    @MainActor
    func testRealLocalPtyCollisionFailureRestoresPromptAndKeepsHistoryClean() async throws {
        let setup = try makeSetup(tag: "collision", payloadBytes: 220_000)
        defer { try? FileManager.default.removeItem(at: setup.root) }
        let existing = setup.receivedDir.appendingPathComponent("payload.bin")
        let sentinel = Data("ORIGINAL-MUST-NOT-BE-OVERWRITTEN".utf8)
        try sentinel.write(to: existing)
        let pty = PtySession()
        let view = MXTerminalView(paneID: UUID())
        view.zModemConfiguration.receiveDirectory = { setup.receivedDir }
        var engineEnvironment = ProcessInfo.processInfo.environment
        engineEnvironment["MACXTERM_LRZSZ_BIN"] = setup.binDir.path
        view.zModemConfiguration.makeEngine = { try ZModemTransfer($0, environment: engineEnvironment) }
        var engineOutputAfterCompletion = Data()
        var finished = false
        var typing = false
        view.onZModemStatus = { text in
            if (text.contains("失败") || text.contains("取消")) && !text.contains("正在") { finished = true }
        }
        view.onInput = { data in
            if !typing, finished { engineOutputAfterCompletion.append(data) }
            pty.write(data: data)
        }
        pty.onOutput = { data in DispatchQueue.main.async { view.feed(data) } }
        XCTAssertTrue(pty.start(command: setup.wrapper.path))
        defer { pty.terminate() }
        let ready = await waitUntil(6) { view.screen.fullText.contains("MacXterm") || view.screen.fullText.contains("%") }
        XCTAssertTrue(ready, "隔离 zsh 应启动并显示提示符")
        try await Task.sleep(nanoseconds: 200_000_000)
        var typed: [String] = []
        let command = "cd \(setup.root.appendingPathComponent("transfer").path) && \(setup.binDir.path)/sz payload.bin"
        runCommand(command, view: view, pty: pty, typed: &typed) { typing = $0 }
        let failed = await waitUntil(15) {
            view.zModemStatusText?.contains("失败") == true && !view.isZModemTransferActive
        }
        XCTAssertTrue(failed, "同名目标应明确失败 status=\(view.zModemStatusText ?? "nil")")
        let prompt = await waitUntil(3) { self.promptVisible(view) }
        XCTAssertTrue(prompt, "失败后应恢复可见提示符: \(view.screen.fullText.debugDescription)")
        let outputCommand = "printf 'ZDM_FAIL_%s_OK\\n' AFTER"
        runCommand(outputCommand, view: view, pty: pty, typed: &typed) { typing = $0 }
        let marker = await waitUntil(4) { view.screen.fullText.contains("ZDM_FAIL_AFTER_OK") }
        XCTAssertTrue(marker, "失败后后续命令应正常执行: \(view.screen.fullText.debugDescription)")
        XCTAssertFalse(view.screen.fullText.contains("no matches found"))
        runCommand("exit", view: view, pty: pty, typed: &typed) { typing = $0 }
        _ = await waitUntil(5) { !pty.isRunning }
        try? await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(setup.historyText, (typed + [""]).joined(separator: "\n"), "失败路径历史也必须只包含真实输入命令")
        XCTAssertTrue(engineOutputAfterCompletion.isEmpty, "失败完成后的迟到引擎输出不得写入 PTY")
        XCTAssertEqual(try Data(contentsOf: existing), sentinel, "同名文件不得被覆盖")
    }

    @MainActor
    func testRealLocalPtySendKeepsShellPromptAndHistoryClean() async throws {
        let setup = try makeSetup(tag: "send", payloadBytes: 600_000)
        defer { try? FileManager.default.removeItem(at: setup.root) }
        let fm = FileManager.default
        let pty = PtySession()
        let view = MXTerminalView(paneID: UUID())
        view.zModemConfiguration.pendingSendFile = { setup.payload }
        var engineEnvironment = ProcessInfo.processInfo.environment
        engineEnvironment["MACXTERM_LRZSZ_BIN"] = setup.binDir.path
        view.zModemConfiguration.makeEngine = { try ZModemTransfer($0, environment: engineEnvironment) }

        var engineOutputAfterCompletion = Data()
        var completionSeen = false
        var typing = false
        view.onZModemStatus = { text in
            if text.contains("完成") && !text.contains("正在") { completionSeen = true }
        }
        view.onInput = { data in
            if !typing, completionSeen { engineOutputAfterCompletion.append(data) }
            pty.write(data: data)
        }
        pty.onOutput = { data in
            DispatchQueue.main.async { view.feed(data) }
        }
        XCTAssertTrue(pty.start(command: setup.wrapper.path))
        defer { pty.terminate() }
        let ready = await waitUntil(6) { view.screen.fullText.contains("MacXterm") || view.screen.fullText.contains("%") }
        XCTAssertTrue(ready, "隔离 zsh 应启动并显示提示符")
        try await Task.sleep(nanoseconds: 200_000_000)

        var typed: [String] = []
        let sentDir = setup.root.appendingPathComponent("sent")
        let command = "cd \(sentDir.path) && \(setup.binDir.path)/rz"
        runCommand(command, view: view, pty: pty, typed: &typed) { typing = $0 }
        let target = sentDir.appendingPathComponent("payload.bin")
        let sent = await waitUntil(15) {
            fm.fileExists(atPath: target.path)
                && (try? Data(contentsOf: target)) == (try? Data(contentsOf: setup.payload))
                && view.zModemStatusText?.contains("完成") == true
                && !view.isZModemTransferActive
        }
        XCTAssertTrue(sent, "真实发送应完成 status=\(view.zModemStatusText ?? "nil")")
        let sendPrompt = await waitUntil(3) { self.promptVisible(view) }
        XCTAssertTrue(sendPrompt, "发送完成后应自动恢复可见提示符: \(view.screen.fullText.debugDescription)")
        let outputCommand = "printf 'ZDM_SEND_%s_OK\\n' AFTER"
        runCommand(outputCommand, view: view, pty: pty, typed: &typed) { typing = $0 }
        let sendMarker = await waitUntil(4) { view.screen.fullText.contains("ZDM_SEND_AFTER_OK") }
        XCTAssertTrue(sendMarker, "后续命令应正常执行")
        XCTAssertFalse(view.screen.fullText.contains("no matches found"), "shell 不应收到尾帧前缀")
        runCommand("exit", view: view, pty: pty, typed: &typed) { typing = $0 }
        _ = await waitUntil(5) { !pty.isRunning }
        try? await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertTrue(fm.fileExists(atPath: setup.history.path), "zsh 应已写出历史文件")
        XCTAssertEqual(setup.historyText, (typed + [""]).joined(separator: "\n"), "历史必须只包含真实输入命令")
        XCTAssertFalse(setup.historyText.contains("**0800"), "历史不应包含协议尾包")
        XCTAssertTrue(engineOutputAfterCompletion.isEmpty, "完成后的迟到引擎输出不得再写入 PTY")
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: setup.payload))
    }
}


@MainActor
final class ZModemSerialBridgeTests: XCTestCase {
    private func realTools() throws -> URL {
        guard let bin = ProcessInfo.processInfo.environment["LRZSZ_TEST_BIN"], !bin.isEmpty,
              FileManager.default.isExecutableFile(atPath: bin + "/sz"),
              FileManager.default.isExecutableFile(atPath: bin + "/rz") else {
            throw XCTSkip("设置 LRZSZ_TEST_BIN 后运行真实 lrzsz 串口桥测试")
        }
        return URL(fileURLWithPath: bin)
    }

    /// 测试体经 @MainActor 在主线程执行；轮询用 Task.sleep 让出主线程，
    /// 主队列上的 PtySession 输出分发与会话完成回调得以正常处理（不得从非主线程驱动 RunLoop.main）。
    @MainActor
    private func waitUntil(_ timeout: TimeInterval = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    @MainActor
    func testSerialBridgeAutoReceivesRealLrzszWithoutRenderingBinary() async throws {
        let bin = try realTools()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zserial-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let received = root.appendingPathComponent("recv")
        try fm.createDirectory(at: received, withIntermediateDirectories: false)
        let payload = root.appendingPathComponent("payload.bin")
        let bytes = Data((0..<200_000).map { UInt8(truncatingIfNeeded: ($0 &* 17) &+ 3) })
        try bytes.write(to: payload)

        let pty = PtySession()
        var terminalText = Data()
        var statuses: [String] = []
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { received }
        var env = ProcessInfo.processInfo.environment
        env["MACXTERM_LRZSZ_BIN"] = bin.path
        config.makeEngine = { try ZModemTransfer($0, environment: env) }
        let bridge = ZModemSerialBridge(
            writeToSerial: { data in pty.write(data: data); return true },
            onTerminal: { terminalText.append($0) },
            onStatus: { statuses.append($0) },
            configuration: config
        )
        pty.onOutput = { data in bridge.accept(data) }
        XCTAssertTrue(pty.start(command: "/bin/sh"))
        pty.write(data: Data("cd \(root.path) && \(bin.path)/sz payload.bin\n".utf8))
        let target = received.appendingPathComponent("payload.bin")
        let ok = await waitUntil(20) {
            (try? Data(contentsOf: target)) == bytes && statuses.contains { $0.contains("接收完成") }
        }
        XCTAssertTrue(ok, "200KB 接收应在预算内完成 status=\(statuses)")
        let tailCleared = await waitUntil(5) { !bridge.isFilteringTail }
        XCTAssertTrue(tailCleared)
        bridge.expireTailIfNeeded()
        XCTAssertFalse(String(decoding: terminalText, as: UTF8.self).contains("**080"), "二进制尾包不得进入串口文本区")
        pty.terminate()
    }

    private final class ZModemSerialHangingEngine: ZModemEngine, @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        func writeFromPeer(_ data: Data) throws {}
        func readForPeer() throws -> Data? {
            // 模拟低速串口挂起：阻塞直到取消，避免依赖外部 lrzsz 二进制版本。
            done.wait()
            return nil
        }
        func cancel() { done.signal() }
        func finish() throws -> [URL] { [] }
    }

    /// 首次读取产出一帧、随后阻塞到取消的引擎：用于写失败路径。
    private final class ZModemSerialOneShotEngine: ZModemEngine, @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var hasEmitted = false
        func writeFromPeer(_ data: Data) throws {}
        func readForPeer() throws -> Data? {
            lock.lock()
            let first = !hasEmitted
            hasEmitted = true
            lock.unlock()
            if first {
                return Data("**".utf8) + Data([0x18, 0x42]) + Data("09000000000234".utf8) + Data([0x0D, 0x8A])
            }
            done.wait()
            return nil
        }
        func cancel() { done.signal() }
        func finish() throws -> [URL] { [] }
    }

    @MainActor
    func testSerialBridgeCancelWritesFullAbortSequenceToSerial() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zserial-cancel-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let captured = root.appendingPathComponent("captured.bin")
        let pty = PtySession()
        var config = ZModemAutoConfiguration()
        // 接收目录必须落在临时目录：默认目录会触碰用户 ~/Downloads，违反测试隔离。
        config.receiveDirectory = { root }
        config.makeEngine = { _ in ZModemSerialHangingEngine() }
        let bridge = ZModemSerialBridge(
            writeToSerial: { data in pty.write(data: data); return true },
            onTerminal: { _ in },
            onStatus: { _ in },
            configuration: config
        )
        pty.onOutput = { data in bridge.accept(data) }
        XCTAssertTrue(pty.start(command: "/bin/sh"))
        // 子进程进入 raw 模式后读取恰好 10 字节取消序列写入文件。
        pty.write(data: Data("stty raw -echo; dd bs=10 count=1 of=\(captured.path) 2>/dev/null; echo CAPTURED_DONE\n".utf8))
        try await Task.sleep(nanoseconds: 350_000_000)
        bridge.accept(Data(ZModemStreamRouter.headerPrefix + [0x30]))
        let started = await waitUntil(5) { bridge.isTransferActive }
        XCTAssertTrue(started, "接收引导头应启动串口 ZModem 会话")
        bridge.cancel()
        let capturedAbort = await waitUntil(5) { (try? Data(contentsOf: captured)) == ZModemAutoSession.abortSequence }
        XCTAssertTrue(capturedAbort, "取消必须把完整 10×CAN 写入串口，不能因部分写丢失")
        XCTAssertFalse(bridge.isTransferActive)
        pty.terminate()
    }

    @MainActor
    func testSerialBridgeAutoSendsRealLrzszWithAuthorizedFile() async throws {
        let bin = try realTools()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zserial-send-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        // 收发分离：发送源与对端 rz 的接收目录必须是不同路径，
        // 否则目标文件就是源文件本身，内容断言退化为自我比较（同路径误通过）。
        let sourceDir = root.appendingPathComponent("src")
        let receiveDir = root.appendingPathComponent("recv")
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: false)
        try fm.createDirectory(at: receiveDir, withIntermediateDirectories: false)
        let source = sourceDir.appendingPathComponent("upload.bin")
        let bytes = Data((0..<120_000).map { UInt8(truncatingIfNeeded: ($0 &* 11) &+ 5) })
        try bytes.write(to: source)
        let pane = UUID()
        let otherPane = UUID()
        // pane 模拟串口通道自身的稳定标识（生产为 MXSerialPanelController.serialChannelID）。
        // 不得清空全局授权（会波及测试间其他窗格的状态）；只登记本通道并在收尾撤销。
        let otherFile = root.appendingPathComponent("other-pane.bin")
        try Data("OTHER-PANE-MUST-SURVIVE".utf8).write(to: otherFile)
        ZModemSendSourceStore.shared.authorize(paneID: otherPane, file: otherFile, destination: "本地终端")
        ZModemSendSourceStore.shared.authorize(paneID: pane, file: source, destination: "串口")
        defer {
            ZModemSendSourceStore.shared.revoke(paneID: pane)
            ZModemSendSourceStore.shared.revoke(paneID: otherPane)
        }

        let pty = PtySession()
        var statuses: [String] = []
        var config = ZModemAutoConfiguration()
        config.sendAuthorization = { ZModemSendSourceStore.shared.authorization(for: pane) }
        config.commitSendAuthorization = { ZModemSendSourceStore.shared.consumeAuthorization($0) }
        config.restoreSendAuthorization = { ZModemSendSourceStore.shared.restoreAuthorization($0) }
        var env = ProcessInfo.processInfo.environment
        env["MACXTERM_LRZSZ_BIN"] = bin.path
        config.makeEngine = { try ZModemTransfer($0, environment: env) }
        let bridge = ZModemSerialBridge(
            writeToSerial: { data in pty.write(data: data); return true },
            onTerminal: { _ in },
            onStatus: { statuses.append($0) },
            configuration: config
        )
        pty.onOutput = { data in bridge.accept(data) }
        XCTAssertTrue(pty.start(command: "/bin/sh"))
        pty.write(data: Data("cd \(receiveDir.path) && \(bin.path)/rz\n".utf8))
        let target = receiveDir.appendingPathComponent("upload.bin")
        let ok = await waitUntil(20) {
            fm.fileExists(atPath: target.path)
                && (try? Data(contentsOf: target)) == bytes
                && statuses.contains { $0.contains("发送完成") }
        }
        XCTAssertTrue(ok, "真实发送应完成 status=\(statuses)")
        XCTAssertEqual(try Data(contentsOf: source), bytes, "发送源文件不得被对端写入触碰")
        XCTAssertNil(ZModemSendSourceStore.shared.authorization(for: pane), "一次性授权应已消费")
        XCTAssertNotNil(ZModemSendSourceStore.shared.authorization(for: otherPane), "其他窗格的授权不得被串口发送消费")
        pty.terminate()
    }

    /// 桥状态必须经内部锁串行化：多线程并发 accept/cancel/expireTailIfNeeded/updateConfiguration 不得崩溃。
    func testSerialBridgeConcurrentAccessStaysConsistent() async throws {
        final class Box<Value>: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Value
            init(_ value: Value) { stored = value }
            func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
        }
        let writes = Box(Data())
        let statuses = Box<[String]>([])
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { FileManager.default.temporaryDirectory }
        config.makeEngine = { _ in ZModemSerialHangingEngine() }
        let bridge = ZModemSerialBridge(
            writeToSerial: { data in writes.mutate { $0.append(data) }; return true },
            onTerminal: { _ in },
            onStatus: { text in statuses.mutate { $0.append(text) } },
            configuration: config
        )
        let header = Data(ZModemStreamRouter.headerPrefix + [0x30])
        let zfin = Data("**".utf8) + Data([0x18, 0x42]) + Data("0800000000022d".utf8) + Data([0x0D, 0x8A])
        let chunks = [header, zfin, Data("plain shell output\r\n".utf8), Data(repeating: 0x18, count: 10), Data()]
        let group = DispatchGroup()
        for index in 0..<4 {
            let queue = DispatchQueue(label: "serial.bridge.stress.\(index)", qos: .utility)
            queue.async(group: group) {
                for round in 0..<120 {
                    bridge.accept(chunks[(index + round) % chunks.count])
                    bridge.expireTailIfNeeded()
                    if round % 31 == 0 { bridge.cancel() }
                    if round % 47 == 0 { bridge.updateConfiguration(config) }
                }
            }
        }
        // 异步上下文不得阻塞等待 DispatchGroup：用 continuation 挂起直到全部 hammer 队列完成。
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { continuation.resume() }
        }
        bridge.cancel()
        XCTAssertFalse(bridge.isTransferActive, "并发压力后取消应清空活动会话")
        XCTAssertFalse(bridge.isFilteringTail)
    }

    /// 串口写满失败（背压超时/端口关闭）必须立即中止会话并给出失败状态，而不是让对端空等。
    @MainActor
    func testSerialBridgeWriteFailureAbortsActiveSession() async throws {
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { FileManager.default.temporaryDirectory }
        config.makeEngine = { _ in ZModemSerialOneShotEngine() }
        var statuses: [String] = []
        let bridge = ZModemSerialBridge(
            writeToSerial: { _ in false },
            onTerminal: { _ in },
            onStatus: { statuses.append($0) },
            configuration: config
        )
        bridge.accept(Data(ZModemStreamRouter.headerPrefix + [0x30]))
        let failed = await waitUntil(8) {
            statuses.contains { $0.contains("失败") && $0.contains("串口写入失败") }
        }
        XCTAssertTrue(failed, "写失败应中止会话并报告 status=\(statuses)")
        XCTAssertFalse(bridge.isTransferActive)
        bridge.cancel()
    }

    /// 引擎或对端挂起（长时间零读写）时停滞看门狗必须以失败收尾，会话不得无限等待。
    @MainActor
    func testSerialBridgeStallWatchdogFailsSilentSession() async throws {
        var config = ZModemAutoConfiguration()
        config.receiveDirectory = { FileManager.default.temporaryDirectory }
        config.stallTimeout = 1
        config.makeEngine = { _ in ZModemSerialHangingEngine() }
        var statuses: [String] = []
        let bridge = ZModemSerialBridge(
            writeToSerial: { _ in true },
            onTerminal: { _ in },
            onStatus: { statuses.append($0) },
            configuration: config
        )
        bridge.accept(Data(ZModemStreamRouter.headerPrefix + [0x30]))
        let failed = await waitUntil(10) { statuses.contains { $0.contains("停滞") } }
        XCTAssertTrue(failed, "静默会话应被停滞看门狗失败收尾 status=\(statuses)")
        XCTAssertFalse(bridge.isTransferActive)
        bridge.cancel()
    }

    /// 串口通道只使用自己的显式选择授权：无串口授权时远端 B01 不得借用其他窗格的授权启动引擎。
    @MainActor
    func testSerialSendDoesNotBorrowOtherPaneAuthorization() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zserial-nograb-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let otherFile = root.appendingPathComponent("other.bin")
        try Data("OTHER-PANE".utf8).write(to: otherFile)
        let otherPane = UUID()
        ZModemSendSourceStore.shared.authorize(paneID: otherPane, file: otherFile, destination: "本地终端")
        defer { ZModemSendSourceStore.shared.revoke(paneID: otherPane) }

        let engineCounterLock = NSLock()
        var engineCreations = 0
        var statuses: [String] = []
        var config = ZModemAutoConfiguration()
        let serialChannelID = UUID()
        config.sendAuthorization = { ZModemSendSourceStore.shared.authorization(for: serialChannelID, destination: "串口") }
        config.makeEngine = { _ in
            engineCounterLock.lock()
            engineCreations += 1
            engineCounterLock.unlock()
            return ZModemSerialHangingEngine()
        }
        let bridge = ZModemSerialBridge(
            writeToSerial: { _ in true },
            onTerminal: { _ in },
            onStatus: { statuses.append($0) },
            configuration: config
        )
        // 远端 rz 请求接收文件：B01 引导头。
        bridge.accept(Data(ZModemStreamRouter.headerPrefix + [0x31]))
        let cancelled = await waitUntil(8) { statuses.contains { $0.contains("没有待发送文件") } }
        XCTAssertTrue(cancelled, "串口无显式选择授权时应取消并提示 status=\(statuses)")
        let creations = engineCounterLock.withLock { engineCreations }
        XCTAssertEqual(creations, 0, "不得借用其他窗格授权启动引擎")
        XCTAssertNotNil(ZModemSendSourceStore.shared.authorization(for: otherPane), "其他窗格的授权必须原样保留")
        bridge.cancel()
    }

    /// 串口面板的文件选择只授权给串口通道本身；关闭面板即撤销待用授权。
    @MainActor
    func testSerialPanelSendFileSelectionIsScopedToSerialChannel() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zserial-panel-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("panel-send.bin")
        try Data("PANEL".utf8).write(to: file)

        let controller = MXSerialPanelController()
        var statuses: [String] = []
        controller.onStatus = { statuses.append($0) }
        controller.localFilePicker = { file }
        controller.chooseSerialSendFile()
        XCTAssertTrue(statuses.contains { $0.contains(file.lastPathComponent) },
                      "选择后状态应提示文件名 status=\(statuses)")
        let authorization = ZModemSendSourceStore.shared.authorization(for: controller.serialChannelIdentifier, destination: "串口")
        XCTAssertNotNil(authorization, "所选文件应只授权给串口通道")
        XCTAssertEqual(authorization?.file, file)
        controller.panelWillClose()
        XCTAssertNil(ZModemSendSourceStore.shared.authorization(for: controller.serialChannelIdentifier),
                     "关闭面板应撤销串口通道的待用授权")
    }
}
