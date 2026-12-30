import Foundation
import XCTest
@testable import MacXterm

/// 通过 MACXTERM_SSH_CONFIG 环境变量 opt-in 读取隔离配置文件，跑通真实白名单解析、
/// 目标与跳板机密钥确认、临时 -F / known_hosts 生成与 ProxyJump 双跳；
/// 全程使用系统临时目录中的隔离 HOME、临时密钥与回环 sshd，不触碰用户 ~/.ssh/config 或真实凭据。
final class SSHConfigOptInIntegrationTests: XCTestCase {
    private static let envKey = "MACXTERM_SSH_CONFIG"

    private func setOptInEnv(_ path: String?) {
        if let path {
            setenv(Self.envKey, path, 1)
        } else {
            unsetenv(Self.envKey)
        }
    }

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
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw XCTSkip("cannot bind") }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &len) }
        }
        guard got == 0 else { throw XCTSkip("cannot getsockname") }
        return UInt16(bigEndian: actual.sin_port)
    }

    private struct IsolatedSSHD {
        let root: URL
        let finalPort: UInt16
        let jumpPort: UInt16
        let keyPath: String
        let configPath: String
        let processes: [Process]

        func path(_ name: String) -> String { root.appendingPathComponent(name).path }

        func stop() {
            for p in processes where p.isRunning { p.terminate() }
            try? FileManager.default.removeItem(at: root)
        }

        func childEnvironment(extra: [String: String] = [:]) -> [String: String] {
            var env = ProcessInfo.processInfo.environment
            env["HOME"] = root.path
            env.removeValue(forKey: "SSH_AUTH_SOCK")
            for (k, v) in extra { env[k] = v }
            return env
        }
    }

    private func startIsolatedSSHD() throws -> IsolatedSSHD {
        guard ["/usr/sbin/sshd", "/usr/bin/ssh-keygen", "/usr/bin/ssh", "/usr/bin/ssh-keyscan"]
                .allSatisfy({ FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("需要隔离 sshd/ssh 工具")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("mx-optin-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        func path(_ name: String) -> String { root.appendingPathComponent(name).path }
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = root.path
        for (_, args) in [
            ("host", ["-q", "-t", "ed25519", "-N", "", "-f", path("host")]),
            ("id_ed25519", ["-q", "-t", "ed25519", "-N", "", "-f", path("id_ed25519")]),
        ] {
            let r = try run("/usr/bin/ssh-keygen", args, env: env)
            XCTAssertEqual(r.status, 0, r.stderr)
        }
        let pub = try String(contentsOfFile: path("id_ed25519.pub"), encoding: .utf8)
        try pub.write(toFile: path("authorized_keys"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path("authorized_keys"))
        let finalPort = try unusedPort()
        let jumpPort = try unusedPort()
        func start(_ port: UInt16, pidFile: String) throws -> Process {
            let cfg = """
            ListenAddress 127.0.0.1
            Port \(port)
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
            let cfgPath = path("sshd_config_\(port)")
            try cfg.write(toFile: cfgPath, atomically: true, encoding: .utf8)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
            proc.arguments = ["-D", "-e", "-f", cfgPath]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.environment = env
            try proc.run()
            let deadline = Date().addingTimeInterval(6)
            while !fm.fileExists(atPath: path(pidFile)) && Date() < deadline { usleep(20_000) }
            guard fm.fileExists(atPath: path(pidFile)) else {
                proc.terminate()
                throw XCTSkip("隔离 sshd \(port) 未启动")
            }
            return proc
        }
        let processes = [try start(finalPort, pidFile: "final.pid"), try start(jumpPort, pidFile: "jump.pid")]
        let configPath = path("ssh_config.isolated")
        let text = """
        # 隔离测试配置：包含危险指令，白名单必须完全忽略
        Host *
            ProxyCommand /bin/false
            LocalCommand /bin/false
            Include /etc/passwd
            PermitLocalCommand yes

        Host bastion
            HostName 127.0.0.1
            Port \(jumpPort)
            User \(NSUserName())
            IdentityFile \(path("id_ed25519"))

        Host final.test
            HostName 127.0.0.1
            Port \(finalPort)
            User \(NSUserName())
            IdentityFile \(path("id_ed25519"))
            ProxyJump \(NSUserName())@bastion

        Host *
            Port 22
            User nobody
        """
        try text.write(toFile: configPath, atomically: true, encoding: .utf8)
        return IsolatedSSHD(root: root, finalPort: finalPort, jumpPort: jumpPort,
                            keyPath: path("id_ed25519"), configPath: configPath, processes: processes)
    }

    func testOptInEnvRunsWhitelistProxyJumpAndCleansTemporaryFiles() async throws {
        let fixture = try startIsolatedSSHD()
        defer { fixture.stop() }
        let previous = ProcessInfo.processInfo.environment[Self.envKey]
        setOptInEnv(fixture.configPath)
        defer { setOptInEnv(previous) }

        let cfg = SSHConfig(host: "final.test", port: 22, user: "fallback",
                            authMethod: .privateKey(path: fixture.keyPath, passphrase: nil))
        let optIn = try XCTUnwrap(SystemSSHSupport.resolvedTargetIfOptedIn(config: cfg))
        XCTAssertEqual(optIn.0.host, "127.0.0.1")
        XCTAssertEqual(optIn.0.port, fixture.finalPort)
        XCTAssertEqual(optIn.0.user, NSUserName())
        XCTAssertEqual(optIn.0.identityFile, fixture.keyPath)
        XCTAssertEqual(optIn.0.proxyJump, "\(NSUserName())@bastion")
        XCTAssertEqual(optIn.0.knownHostsTargets.count, 2)
        XCTAssertEqual(optIn.1.path, fixture.configPath)

        var confirmationDisplays: [String] = []
        let material = try await SystemSSHSupport.prepareHostKeys(config: cfg) { display in
            confirmationDisplays.append(display)
            return true
        }
        defer { SystemSSHSupport.cleanupHostKeyMaterial(material) }
        XCTAssertEqual(confirmationDisplays.count, 2, "逐跳确认：跳板机与最终目标各一次")
        XCTAssertTrue(confirmationDisplays.contains { $0.contains("127.0.0.1:\(fixture.finalPort)") })
        XCTAssertTrue(confirmationDisplays.contains { $0.contains("127.0.0.1:\(fixture.jumpPort)") })
        XCTAssertEqual(material.entries.count, 2)
        let tempConfig = try XCTUnwrap(material.tempConfigURL)
        let tempConfigPath = tempConfig.path
        let knownHostsPath = material.knownHostsURL.path
        let generated = try String(contentsOf: tempConfig, encoding: .utf8)
        XCTAssertFalse(generated.contains("ProxyCommand"))
        XCTAssertFalse(generated.contains("LocalCommand"))
        XCTAssertFalse(generated.contains("Include"))
        XCTAssertTrue(generated.contains("ProxyJump \(NSUserName())@bastion"))
        XCTAssertTrue(generated.contains("StrictHostKeyChecking yes"))
        let bastionPos = try XCTUnwrap(generated.range(of: "Host bastion")?.lowerBound)
        let finalPos = try XCTUnwrap(generated.range(of: "Host final.test")?.lowerBound)
        let wildcardOverridePos = try XCTUnwrap(generated.range(of: "Host *\n    User nobody")?.lowerBound)
        XCTAssertLessThan(bastionPos, wildcardOverridePos, "跳板机段必须早于后续 Host * 覆盖项")
        XCTAssertLessThan(finalPos, wildcardOverridePos, "最终目标段必须早于后续 Host * 覆盖项")
        let attrs = try FileManager.default.attributesOfItem(atPath: tempConfigPath)
        XCTAssertEqual(attrs[.posixPermissions] as? NSNumber, 0o600)

        let plan = SystemSSHAuthPlan.encryptedPrivateKey(path: fixture.keyPath, passphrase: "unused-in-isolated-ssh")
        let args = try SystemSSHSupport.makeTerminalArguments(config: cfg, knownHostsURL: material.knownHostsURL,
                                                              plan: plan, resolved: material.resolved,
                                                              configFileURL: tempConfig)
        XCTAssertEqual(args[1], tempConfigPath)
        // 用终端参数里的 -F/known_hosts 与内部别名追加一条非交互命令，验证真实 ProxyJump 数据流。
        var directArgs = args
        directArgs.removeAll { $0 == "-tt" || $0 == "-v" }
        directArgs.insert(contentsOf: ["-o", "BatchMode=yes"], at: 0)
        directArgs.append("echo OPTIN_PROXY_JUMP_OK")
        let direct = try run("/usr/bin/ssh", directArgs, env: fixture.childEnvironment(extra: [Self.envKey: fixture.configPath]))
        XCTAssertEqual(direct.status, 0, "隔离 MACXTERM_SSH_CONFIG ProxyJump 失败：\(direct.stderr)")
        XCTAssertTrue(direct.stdout.contains("OPTIN_PROXY_JUMP_OK"), "stdout=\(direct.stdout)")

        SystemSSHSupport.cleanupHostKeyMaterial(material)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempConfigPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: knownHostsPath))
    }

    func testOptInRejectsConfirmationAndDangerousValues() async throws {
        let fixture = try startIsolatedSSHD()
        defer { fixture.stop() }
        let previous = ProcessInfo.processInfo.environment[Self.envKey]
        defer { setOptInEnv(previous) }

        let cfg = SSHConfig(host: "final.test", port: 22, user: "fallback",
                            authMethod: .privateKey(path: fixture.keyPath, passphrase: nil))
        setOptInEnv(fixture.configPath)
        do {
            _ = try await SystemSSHSupport.prepareHostKeys(config: cfg) { _ in false }
            XCTFail("拒绝主机密钥确认时必须抛 hostKeyRejected")
        } catch let error as SSHError {
            XCTAssertEqual(error, .hostKeyRejected)
        }

        let badConfig = fixture.root.appendingPathComponent("bad_ssh_config")
        try "Host final.test\n  ProxyJump user@host;rm -rf /\n".write(to: badConfig, atomically: true, encoding: .utf8)
        setOptInEnv(badConfig.path)
        do {
            _ = try SystemSSHSupport.resolvedTargetIfOptedIn(config: cfg)
            XCTFail("危险 ProxyJump 值必须被拒绝")
        } catch let error as SSHConfigWhitelistError {
            XCTAssertEqual(error, .unsafeValue("proxyjump"))
        }

        setOptInEnv(nil)
        XCTAssertNil(try SystemSSHSupport.resolvedTargetIfOptedIn(config: cfg), "未设置环境变量时不得读取任何配置")
        setOptInEnv(fixture.root.appendingPathComponent("missing_config").path)
        XCTAssertThrowsError(try SystemSSHSupport.resolvedTargetIfOptedIn(config: cfg)) { error in
            XCTAssertNotNil(error as? SSHError)
        }
    }

    func testStructuredConfirmationGroupsBastionAndFinalTarget() async throws {
        let fixture = try startIsolatedSSHD()
        defer { fixture.stop() }
        let previous = ProcessInfo.processInfo.environment[Self.envKey]
        setOptInEnv(fixture.configPath)
        defer {
            setOptInEnv(previous)
            SSHConfigOptInState.shared.clear()
        }

        let cfg = SSHConfig(host: "final.test", port: 22, user: "fallback",
                            authMethod: .privateKey(path: fixture.keyPath, passphrase: nil))
        var receivedHops: [SystemSSHSupport.SystemSSHHostKeyConfirmationHop] = []
        let material = try await SystemSSHSupport.prepareGroupedHostKeys(config: cfg) { hop in
            receivedHops.append(hop)
            return true
        }
        defer { SystemSSHSupport.cleanupHostKeyMaterial(material) }
        // 逐跳确认：跳板在前、最终目标最后，每跳含身份用户与真实地址。
        XCTAssertEqual(receivedHops.count, 2)
        XCTAssertEqual(receivedHops[0].role, .jump)
        XCTAssertEqual(receivedHops[0].alias, "bastion")
        XCTAssertEqual(receivedHops[0].port, fixture.jumpPort)
        XCTAssertEqual(receivedHops[0].user, NSUserName())
        XCTAssertTrue(receivedHops[0].displayText.contains("\(NSUserName())@127.0.0.1:\(fixture.jumpPort)"))
        XCTAssertEqual(receivedHops[1].role, .finalTarget)
        XCTAssertEqual(receivedHops[1].port, fixture.finalPort)
        // material.confirmation 保留全链结构化记录（跳板机/最终目标分组）。
        let confirmation = try XCTUnwrap(material.confirmation)
        XCTAssertEqual(confirmation.jumpHops.count, 1)
        XCTAssertEqual(confirmation.jumpHops[0].alias, "bastion")
        XCTAssertEqual(confirmation.finalHop?.port, fixture.finalPort)
        XCTAssertTrue(confirmation.displayText.contains("跳板机（1 跳）:"))
        XCTAssertTrue(confirmation.displayText.contains("最终目标:"))
        XCTAssertEqual(SSHConfigOptInState.shared.current, .appliedToSystemSSH(configPath: fixture.configPath))
    }
}
