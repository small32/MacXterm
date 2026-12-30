import Foundation
import XCTest
@testable import MacXterm

/// 用隔离回环 sshd 验证白名单 ssh_config 生成的临时 -F 配置在严格 known_hosts 下可完成 ProxyJump 双跳；
/// 不读取用户 ~/.ssh/config 或任何真实凭据。
final class SSHProxyJumpIntegrationTests: XCTestCase {
    private func run(_ executable: String, _ args: [String], env: [String: String]? = nil) throws -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        if let env { proc.environment = env }
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        try proc.run()
        let stdout = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        proc.waitUntilExit()
        return (proc.terminationStatus, stdout, stderr)
    }

    private func unusedPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("cannot create socket") }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                               sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
                               sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bindResult == 0 else { throw XCTSkip("cannot bind") }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let getResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &len) }
        }
        guard getResult == 0 else { throw XCTSkip("cannot getsockname") }
        return UInt16(bigEndian: bound.sin_port)
    }

    func testProxyJumpWithWhitelistConfigAndStrictKnownHosts() async throws {
        guard ["/usr/sbin/sshd", "/usr/bin/ssh-keygen", "/usr/bin/ssh", "/usr/bin/ssh-keyscan"]
                .allSatisfy({ FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("需要隔离 sshd/ssh 工具")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("mx-proxyjump-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        func path(_ name: String) -> String { root.appendingPathComponent(name).path }
        for (_, args) in [
            ("host", ["-q", "-t", "ed25519", "-N", "", "-f", path("host")]),
            ("id_ed25519", ["-q", "-t", "ed25519", "-N", "", "-f", path("id_ed25519")]),
        ] {
            let r = try run("/usr/bin/ssh-keygen", args)
            XCTAssertEqual(r.status, 0, r.stderr)
        }
        let pub = try String(contentsOfFile: path("id_ed25519.pub"), encoding: .utf8)
        try pub.write(toFile: path("authorized_keys"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path("authorized_keys"))
        let port = try unusedPort()
        let jumpPort = try unusedPort()
        func startSSHD(_ listenPort: UInt16, pidFile: String) throws -> Process {
            let cfg = """
        ListenAddress 127.0.0.1
        Port \(listenPort)
        HostKey "\(path("host"))"
        AuthorizedKeysFile "\(path("authorized_keys"))"
        PidFile "\(path(pidFile))"
        AllowUsers \(NSUserName())
        PubkeyAuthentication yes
        AuthenticationMethods publickey
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        UsePAM no
        StrictModes no
        UseDNS no
        GSSAPIAuthentication no
        MaxSessions 10
        MaxStartups 10
        """
            let configPath = path("sshd_config_\(listenPort)")
            try cfg.write(toFile: configPath, atomically: true, encoding: .utf8)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
            proc.arguments = ["-D", "-e", "-f", configPath]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            let deadline = Date().addingTimeInterval(6)
            while !fm.fileExists(atPath: path(pidFile)) && Date() < deadline { usleep(20_000) }
            XCTAssertTrue(fm.fileExists(atPath: path(pidFile)), "隔离 sshd \(listenPort) 未启动")
            return proc
        }
        let sshd = try startSSHD(port, pidFile: "sshd_final.pid")
        let jumpSshd = try startSSHD(jumpPort, pidFile: "sshd_jump.pid")
        defer { if sshd.isRunning { sshd.terminate() }; if jumpSshd.isRunning { jumpSshd.terminate() } }

        let keys = try await SystemSSHSupport.fetchHostKeys(host: "127.0.0.1", port: port)
        let jumpKeys = try await SystemSSHSupport.fetchHostKeys(host: "127.0.0.1", port: jumpPort)
        guard let preferred = keys.first, let jumpPreferred = jumpKeys.first else { return XCTFail("keyscan 未返回主机密钥") }
        let known = try SystemSSHSupport.makeTemporaryKnownHosts(entries: [
            ("127.0.0.1", port, [preferred]),
            ("127.0.0.1", jumpPort, [jumpPreferred]),
        ])
        defer { SystemSSHSupport.removeTemporaryKnownHosts(known) }

        let configText = """
        Host bastion
            HostName 127.0.0.1
            Port \(jumpPort)
            User \(NSUserName())
            IdentityFile \(path("id_ed25519"))

        Host final.test
            HostName 127.0.0.1
            Port \(port)
            User \(NSUserName())
            IdentityFile \(path("id_ed25519"))
            ProxyJump \(NSUserName())@bastion
        """
        let resolved = try SSHConfigWhitelist.resolve(host: "final.test", user: NSUserName(), port: 22, configText: configText)
        XCTAssertEqual(resolved.host, "127.0.0.1")
        XCTAssertEqual(resolved.proxyJump, "\(NSUserName())@bastion")
        XCTAssertEqual(resolved.knownHostsTargets.count, 2)
        let tempConfig = try SSHConfigWhitelist.makeTemporaryConfig(resolved: resolved, knownHostsURL: known)
        defer { SSHConfigWhitelist.removeTemporaryConfig(tempConfig) }

        let result = try run("/usr/bin/ssh", ["-F", tempConfig.path, "-o", "BatchMode=yes", "--", SSHConfigWhitelist.finalHostAlias, "echo PROXY_JUMP_OK"])
        XCTAssertEqual(result.status, 0, "ProxyJump 失败：\(result.stderr)")
        XCTAssertTrue(result.stdout.contains("PROXY_JUMP_OK"), "stdout=\(result.stdout)")
    }
}
