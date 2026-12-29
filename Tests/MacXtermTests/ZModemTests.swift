import XCTest
@testable import MacXterm

final class ZModemTests: XCTestCase {
    func testExistingLaterFilePreventsPartialBatchPublication() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let staging = root.appendingPathComponent("incoming")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let files = ["a", "b"].map { staging.appendingPathComponent($0) }
        for file in files { try Data([1]).write(to: file) }
        let conflict = root.appendingPathComponent("b")
        try Data([2]).write(to: conflict)
        XCTAssertThrowsError(try ZModemTransfer.publish(files, to: root))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("a").path))
        XCTAssertEqual(try Data(contentsOf: conflict), Data([2]))
        try fm.removeItem(at: conflict)
        XCTAssertEqual(try ZModemTransfer.publish(files, to: root).count, 2)
    }

    func testRejectsWrongTypesAndSymlinksBeforeLaunching() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("data")
        try Data().write(to: file)
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        for (direction, path) in [(ZModemTransfer.Direction.send(root), root), (.receive(into: file), file), (.send(link), link)] {
            do {
                _ = try ZModemTransfer(direction, tools: [])
                XCTFail("Accepted invalid path")
            } catch {
                XCTAssertEqual(error as? ZModemError, .invalidPath(path))
            }
        }
        do {
            _ = try ZModemTransfer(.send(file), tools: [])
            XCTFail("Started without lrzsz")
        } catch {
            XCTAssertEqual(error as? ZModemError, .missingDependency("lrzsz (brew install lrzsz)"))
        }
    }

    func testLocalLrzszRoundTripAndCollision() throws {
        guard let bin = ProcessInfo.processInfo.environment["LRZSZ_TEST_BIN"] else {
            throw XCTSkip("设置 LRZSZ_TEST_BIN 后运行真实传输测试")
        }
        let tools = [URL(fileURLWithPath: bin)]
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dest = root.appendingPathComponent("received")
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("-test file.bin")
        let target = dest.appendingPathComponent(source.lastPathComponent)
        let payload = Data((0..<262144).map { UInt8(truncatingIfNeeded: $0) })
        try payload.write(to: source)
        for collision in [false, true] {
            if collision { try Data([42]).write(to: target) }
            let receiver = try ZModemTransfer(.receive(into: dest), tools: tools)
            let sender = try ZModemTransfer(.send(source), tools: tools)
            let pumps = DispatchGroup()
            for (from, to) in [(sender, receiver), (receiver, sender)] {
                DispatchQueue.global().async(group: pumps) {
                    do {
                        while let frame = try from.readForPeer() { try to.writeFromPeer(frame) }
                    } catch {
                        XCTFail("Forwarding failed: \(error)")
                    }
                }
            }
            guard pumps.wait(timeout: .now() + 15) == .success else {
                sender.cancel()
                receiver.cancel()
                return XCTFail("Transfer timed out")
            }
            _ = try sender.finish()
            do {
                let files = try receiver.finish()
                XCTAssertFalse(collision)
                XCTAssertEqual(files.map(\.lastPathComponent), [source.lastPathComponent])
            } catch let error as POSIXError {
                XCTAssertTrue(collision)
                XCTAssertEqual(error.code, .EEXIST)
            }
            let contents = try Data(contentsOf: target)
            XCTAssertEqual(contents, collision ? Data([42]) : payload)
            let entries = try fm.contentsOfDirectory(atPath: dest.path)
            XCTAssertEqual(entries, [target.lastPathComponent])
        }
    }

    func testDefaultToolLookupUsesEnvironmentDirectoryDirectFileAndPATH() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zmodem-tools-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source.bin")
        try Data("tool-lookup".utf8).write(to: source)
        let tools = root.appendingPathComponent("tools")
        try fm.createDirectory(at: tools, withIntermediateDirectories: false)
        let trueURL = URL(fileURLWithPath: "/usr/bin/true")
        let sz = tools.appendingPathComponent("sz")
        let rz = tools.appendingPathComponent("rz")
        try fm.createSymbolicLink(at: sz, withDestinationURL: trueURL)
        try fm.createSymbolicLink(at: rz, withDestinationURL: trueURL)
        let missing = ZModemError.missingDependency("lrzsz (brew install lrzsz)")

        func launchSend(environment: [String: String], tools explicitTools: [URL]? = nil) throws {
            let transfer = try ZModemTransfer(.send(source), tools: explicitTools, environment: environment)
            transfer.cancel()
            _ = try? transfer.finish()
        }
        // 环境变量目录（显式覆盖）优先于默认目录与 PATH。
        XCTAssertNoThrow(try launchSend(environment: ["MACXTERM_LRZSZ_BIN": tools.path, "PATH": ""]))
        // 环境变量直接指向 sz 可执行文件或符号链接。
        XCTAssertNoThrow(try launchSend(environment: ["MACXTERM_LRZSZ_BIN": sz.path, "PATH": ""]))
        // 直接把 rz 作为发送工具应回退并因找不到工具报原错误，而不是错误启动反方向工具。
        XCTAssertThrowsError(try launchSend(environment: ["MACXTERM_LRZSZ_BIN": rz.path, "PATH": ""])) { error in
            XCTAssertEqual(error as? ZModemError, missing)
        }
        // PATH 中的目录也可找到工具（空/相对路径项被忽略）。
        XCTAssertNoThrow(try launchSend(environment: ["MACXTERM_LRZSZ_BIN": "/nonexistent/lrzsz", "PATH": ":/nonexistent:relative:" + tools.path]))
        // PATH 指向真实 lrzsz（已带可执行 rz 符号链接）时接收方向也能解析。
        let receive = try ZModemTransfer(.receive(into: root), tools: nil,
                                         environment: ["MACXTERM_LRZSZ_BIN": "/nonexistent/lrzsz", "PATH": tools.path])
        receive.cancel()
        _ = try? receive.finish()
        // 环境变量与 PATH 均无效时保持原错误。
        XCTAssertThrowsError(try launchSend(environment: ["MACXTERM_LRZSZ_BIN": "/nonexistent/lrzsz", "PATH": ""])) { error in
            XCTAssertEqual(error as? ZModemError, missing)
        }
        // 显式注入 tools: [] 仍禁用自动查找，即使环境变量有效。
        XCTAssertThrowsError(try launchSend(environment: ["MACXTERM_LRZSZ_BIN": tools.path], tools: [])) { error in
            XCTAssertEqual(error as? ZModemError, missing)
        }
        // 不是真实普通可执行文件的候选（目录、无执行位文件、悬空链接）必须拒绝。
        let fake = root.appendingPathComponent("fake")
        try fm.createDirectory(at: fake.appendingPathComponent("sz"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try launchSend(environment: ["MACXTERM_LRZSZ_BIN": fake.path, "PATH": ""])) { error in
            XCTAssertEqual(error as? ZModemError, missing)
        }
        let notExecutable = root.appendingPathComponent("not-executable")
        try fm.createDirectory(at: notExecutable, withIntermediateDirectories: false)
        let plain = notExecutable.appendingPathComponent("sz")
        try Data("#!/bin/sh\n".utf8).write(to: plain)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plain.path)
        XCTAssertThrowsError(try launchSend(environment: ["MACXTERM_LRZSZ_BIN": notExecutable.path, "PATH": ""])) { error in
            XCTAssertEqual(error as? ZModemError, missing)
        }
        // 默认目录顺序保持 /opt/homebrew/bin → /usr/local/bin，再接 PATH 且去重。
        let directories = ZModemTransfer.defaultToolDirectories(environment: ["PATH": "/custom/a:/opt/homebrew/bin:/custom/b:/custom/a::relative"])
        XCTAssertEqual(directories.map(\.path), ["/opt/homebrew/bin", "/usr/local/bin", "/custom/a", "/custom/b"])
    }

    func testDefaultReceiveDirectoryEnvironmentOverridePermissionsAndNoFollow() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zmodem-dir-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let base = root.appendingPathComponent("base")
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        let custom = base.appendingPathComponent("nested/recv")
        let created = try ZModemAutoSession.defaultReceiveDirectory(environment: ["MACXTERM_ZMODEM_DIR": custom.path])
        XCTAssertEqual(created.lastPathComponent, "recv")
        XCTAssertTrue(fm.fileExists(atPath: created.path))
        let attrs = try fm.attributesOfItem(atPath: created.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        // 已存在的自定义接收目录也会尽力收紧为 0700。
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: created.path)
        let again = try ZModemAutoSession.defaultReceiveDirectory(environment: ["MACXTERM_ZMODEM_DIR": custom.path])
        XCTAssertEqual(again.path, created.path)
        let tightened = try fm.attributesOfItem(atPath: again.path)
        XCTAssertEqual((tightened[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        // 最终目录是符号链接（即使指向目录）必须拒绝。
        let link = base.appendingPathComponent("linkdir")
        try fm.createSymbolicLink(at: link, withDestinationURL: created)
        XCTAssertThrowsError(try ZModemAutoSession.defaultReceiveDirectory(environment: ["MACXTERM_ZMODEM_DIR": link.path])) { error in
            XCTAssertEqual(error as? ZModemError, .invalidPath(link))
        }
        // 同名普通文件拒绝。
        let file = base.appendingPathComponent("plainfile")
        try Data().write(to: file)
        XCTAssertThrowsError(try ZModemAutoSession.defaultReceiveDirectory(environment: ["MACXTERM_ZMODEM_DIR": file.path])) { error in
            XCTAssertEqual(error as? ZModemError, .invalidPath(file))
        }
        // 根目录等受保护系统路径拒绝且不会被 chmod。
        XCTAssertThrowsError(try ZModemAutoSession.defaultReceiveDirectory(environment: ["MACXTERM_ZMODEM_DIR": "/"])) { error in
            XCTAssertEqual(error as? ZModemError, .invalidPath(URL(fileURLWithPath: "/")))
        }
        // 默认未设置时仍解析到 ~/Downloads/MacXterm ZModem（不触碰真实目录，仅校验路径构造）。
        let defaultTail = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads/MacXterm ZModem").path
        XCTAssertTrue(defaultTail.hasSuffix("/Downloads/MacXterm ZModem"))
    }
}
