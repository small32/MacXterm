import XCTest
import Foundation
import Darwin
@testable import MacXterm

/// 回归：经 material 传入 SystemSSHSession 的临时 known_hosts 必须由会话负责清理。
/// 修复前 startLocked 只把 material.knownHostsURL 当作 ssh 参数使用、不登记清理归属，
/// 导致每次系统 ssh 终端连接都在临时目录泄漏一个 macxterm-known-hosts-* 文件。
final class SystemSSHSessionKnownHostsCleanupTests: XCTestCase {
    private func makeMaterial() throws -> (material: SystemSSHSupport.SystemSSHHostKeyMaterial, url: URL) {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh") else {
            throw XCTSkip("系统 ssh 不可用")
        }
        // 合成一条结构合法的 ed25519 主机密钥行：makeTemporaryKnownHosts 只校验类型白名单。
        let blob = Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data(repeating: 7, count: 32)
        let line = HostKeyLine(keyType: "ssh-ed25519",
                               base64: blob.base64EncodedString(),
                               blob: blob,
                               fingerprint: HostKeyFingerprint.fingerprint(blob: blob))
        let entries: [(host: String, port: UInt16, keys: [HostKeyLine])] = [("example.test", 2222, [line])]
        let url = try SystemSSHSupport.makeTemporaryKnownHosts(entries: entries)
        let material = SystemSSHSupport.SystemSSHHostKeyMaterial(entries: entries,
                                                                 knownHostsURL: url,
                                                                 tempConfigURL: nil,
                                                                 resolved: nil)
        return (material, url)
    }

    func testSessionDeletesMaterialKnownHostsAfterProcessExit() throws {
        let (material, url) = try makeMaterial()
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        // 127.0.0.1:1 无服务监听且 BatchMode 下无交互提示：ssh 很快退出，会话进入收尾并清理 known_hosts。
        let config = SSHConfig(host: "127.0.0.1", port: 1, user: NSUserName(), timeout: 2)
        let session = try SystemSSHSession(config: config, hostKeys: [], material: material,
                                           plan: .rsaPrivateKey(path: "/dev/null"))
        try session.start(cols: 80, rows: 24)
        let deadline = Date().addingTimeInterval(20)
        while session.isRunning && Date() < deadline {
            usleep(20_000)
        }
        XCTAssertFalse(session.isRunning, "ssh 进程应已退出")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "会话结束后 material 的临时 known_hosts 必须被删除")
        session.close()
    }

    func testSessionDeletesMaterialKnownHostsOnStartFailureCleanup() throws {
        let (material, url) = try makeMaterial()
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        let config = SSHConfig(host: "127.0.0.1", port: 1, user: NSUserName(), timeout: 2)
        // agent 方案在缺少 SSH_AUTH_SOCK 时 startLocked 必须在启动子进程前失败并清理临时文件。
        let previous = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        unsetenv("SSH_AUTH_SOCK")
        defer {
            if let previous { setenv("SSH_AUTH_SOCK", previous, 1) }
        }
        let session = try SystemSSHSession(config: config, hostKeys: [], material: material, plan: .agent)
        do {
            try session.start(cols: 80, rows: 24)
            XCTFail("缺少 SSH_AUTH_SOCK 时 agent 方案不应启动成功")
        } catch {
            // 预期失败路径。
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "start 失败后 material 的临时 known_hosts 必须被清理")
    }
}