import Foundation
import XCTest
import Darwin
@testable import MacXterm

/// ProxyJump 链式取密钥隔离测试：
/// - 纯函数：扫描计划（最终目标在跳板链存在时永不直扫）、隧道配置身份限制、缓存键、lsof 解析；
/// - 集成：回环双 sshd + 临时密钥（无真实凭据/真实服务器），用直扫观察器断言第二跳起 keyscan
///   仅连接回环隧道端口、绝不直连回退，以及任一跳拒绝后立即停止并清理全部临时文件。
final class SSHChainHostKeyScanTests: XCTestCase {
    private static let envKey = "MACXTERM_SSH_CONFIG"

    private func setOptInEnv(_ path: String?) {
        if let path {
            setenv(Self.envKey, path, 1)
        } else {
            unsetenv(Self.envKey)
        }
    }

    private func run(_ executable: String, _ args: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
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
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { throw XCTSkip("cannot bind") }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let getResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard getResult == 0 else { throw XCTSkip("cannot getsockname") }
        return UInt16(bigEndian: bound.sin_port)
    }

    /// 统计系统临时目录中指定前缀的残留条目数（前后对比断言无泄漏）。
    private func temporaryFileCount(prefix: String) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory())) ?? []
        return names.filter { $0.hasPrefix(prefix) }.count
    }

    /// 在给定时间内探测回环端口是否可连接（隧道清理后应拒绝连接）。
    private func loopbackPortAccepts(port: UInt16, within: TimeInterval = 1.0) -> Bool {
        let deadline = Date().addingTimeInterval(within)
        while Date() < deadline {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            if fd >= 0 {
                var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                       sin_port: port.bigEndian,
                                       sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
                                       sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
                let connected = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                Darwin.close(fd)
                if connected == 0 { return true }
            }
            usleep(50_000)
        }
        return false
    }

    private func sampleKeyLine() -> HostKeyLine {
        let blob = Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data(repeating: 7, count: 32)
        return HostKeyLine(keyType: "ssh-ed25519", base64: blob.base64EncodedString(), blob: blob,
                           fingerprint: HostKeyFingerprint.fingerprint(blob: blob))
    }

    // MARK: - 纯函数：扫描计划

    func testPlanSingleJumpRoutesFinalThroughTunnelNeverDirect() throws {
        let resolved = try SSHConfigWhitelist.resolve(host: "final.test", user: "app", port: 22, configText: """
        Host bastion
            HostName 10.0.0.9
            Port 2222
            User jumpuser
            IdentityFile /tmp/mx-id-bastion

        Host final.test
            HostName 10.0.0.3
            Port 2203
            User app
            IdentityFile /tmp/mx-id-final
            ProxyJump jumpuser@bastion
        """)
        let steps = SystemSSHChainScan.plan(resolved: resolved, config: SSHConfig(host: "final.test", user: "app"))
        XCTAssertEqual(steps.count, 2)
        XCTAssertEqual(steps[0].role, .jump)
        XCTAssertEqual(steps[0].order, 1)
        XCTAssertEqual(steps[0].endpoint.host, "10.0.0.9")
        XCTAssertEqual(steps[0].endpoint.port, 2222)
        XCTAssertEqual(steps[0].endpoint.user, "jumpuser")
        XCTAssertEqual(steps[0].endpoint.identityFile, "/tmp/mx-id-bastion")
        if case .direct = steps[0].route {} else { XCTFail("跳板链第一跳应直扫") }
        XCTAssertEqual(steps[1].role, .finalTarget)
        XCTAssertEqual(steps[1].order, 2)
        XCTAssertEqual(steps[1].endpoint.host, "10.0.0.3")
        XCTAssertEqual(steps[1].endpoint.port, 2203)
        guard case .tunnel(let destination, let preceding) = steps[1].route else {
            return XCTFail("跳板链存在时最终目标必须经隧道，禁止直扫")
        }
        XCTAssertEqual(destination.host, "10.0.0.9")
        XCTAssertEqual(destination.port, 2222)
        XCTAssertEqual(preceding.count, 0)
    }

    func testPlanMultiHopChainOrderAndRelay() throws {
        let resolved = try SSHConfigWhitelist.resolve(host: "final.test", user: "app", port: 22, configText: """
        Host jump1
            HostName 10.0.0.1
            Port 2201
            User j1

        Host jump2
            HostName 10.0.0.2
            Port 2202

        Host final.test
            HostName 10.0.0.3
            Port 2203
            User app
            ProxyJump j1@jump1,jump2
        """)
        let steps = SystemSSHChainScan.plan(resolved: resolved, config: SSHConfig(host: "final.test", user: "app"))
        XCTAssertEqual(steps.count, 3)
        XCTAssertEqual(steps.map(\.order), [1, 2, 3])
        XCTAssertEqual(steps.map(\.role), [.jump, .jump, .finalTarget])
        guard case .tunnel(let firstRelay, let firstPreceding) = steps[1].route else {
            return XCTFail("第二跳应经第一跳的隧道")
        }
        XCTAssertEqual(firstRelay.host, "10.0.0.1")
        XCTAssertEqual(firstRelay.port, 2201)
        XCTAssertEqual(firstPreceding.count, 0)
        guard case .tunnel(let finalRelay, let finalPreceding) = steps[2].route else {
            return XCTFail("最终目标应经最后一跳的隧道")
        }
        XCTAssertEqual(finalRelay.host, "10.0.0.2")
        XCTAssertEqual(finalRelay.port, 2202)
        XCTAssertEqual(finalPreceding.map(\.host), ["10.0.0.1"])
        // jump2 未显式配置用户：沿用最终目标用户（非凭据，口径同真实 -J）。
        XCTAssertEqual(finalRelay.user, "app")
    }

    func testPlanWithoutJumpChainScansFinalDirectly() throws {
        let config = SSHConfig(host: "10.0.0.1", user: "app")
        let noOptIn = SystemSSHChainScan.plan(resolved: nil, config: config)
        XCTAssertEqual(noOptIn.count, 1)
        XCTAssertEqual(noOptIn[0].role, .finalTarget)
        if case .direct = noOptIn[0].route {} else { XCTFail("未 opt-in 时最终目标应直扫") }

        let resolved = try SSHConfigWhitelist.resolve(host: "10.0.0.1", user: "app", port: 22,
                                                      configText: "Host 10.0.0.1\n  User app\n")
        let steps = SystemSSHChainScan.plan(resolved: resolved, config: config)
        XCTAssertEqual(steps.count, 1)
        XCTAssertEqual(steps[0].role, .finalTarget)
        if case .direct = steps[0].route {} else { XCTFail("未配置 ProxyJump 时应直扫") }
    }

    func testForwardTargetSpecBracketsIPv6() {
        XCTAssertEqual(SystemSSHChainScan.forwardTargetSpec("10.0.0.1"), "10.0.0.1")
        XCTAssertEqual(SystemSSHChainScan.forwardTargetSpec("::1"), "[::1]")
        XCTAssertEqual(SystemSSHChainScan.forwardTargetSpec("[::1]"), "[::1]")
    }

    func testTunnelConfigRestrictsIdentityAndEnforcesStrictHostKeys() throws {
        let knownHosts = try SystemSSHSupport.makeTemporaryKnownHosts(entries: [("10.0.0.9", 2222, [sampleKeyLine()])])
        defer { SystemSSHSupport.removeTemporaryKnownHosts(knownHosts) }
        let destination = SSHChainHopEndpoint(host: "10.0.0.9", port: 2222, user: "jumpuser",
                                              identityFile: "/tmp/mx-id-bastion")
        let preceding = SSHChainHopEndpoint(host: "10.0.0.8", port: 2200, user: "outer")
        let url = try SystemSSHChainScan.makeTunnelConfig(destination: destination, preceding: [preceding],
                                                          knownHostsURL: knownHosts, connectTimeoutSeconds: 7,
                                                          agentAuthorized: false)
        defer { SSHConfigWhitelist.removeTemporaryConfig(url) }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attrs[.posixPermissions] as? NSNumber, 0o600)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("Host \(SystemSSHChainScan.relayConfigAlias)"))
        XCTAssertTrue(text.contains("HostName 10.0.0.9"))
        XCTAssertTrue(text.contains("IdentityFile /tmp/mx-id-bastion"))
        XCTAssertTrue(text.contains("ProxyJump \(SystemSSHChainScan.jumpConfigAlias(0))"))
        XCTAssertTrue(text.contains("Host \(SystemSSHChainScan.jumpConfigAlias(0))"))
        // 未显式配置身份的跳：IdentityFile none 禁用默认用户身份。
        XCTAssertTrue(text.contains("IdentityFile none"))
        // agent 未授权：禁用 agent；严格主机密钥与临时 known_hosts。
        XCTAssertTrue(text.contains("IdentityAgent none"))
        XCTAssertTrue(text.contains("StrictHostKeyChecking yes"))
        XCTAssertTrue(text.contains("GlobalKnownHostsFile /dev/null"))
        XCTAssertTrue(text.contains("UserKnownHostsFile \"\(knownHosts.path)\""))
        XCTAssertTrue(text.contains("ExitOnForwardFailure yes"))
    }

    func testApprovedFingerprintCacheKeyIncludesHostPortAndFingerprint() {
        let key = MXSSHReconnectController.approvedFingerprintCacheKey(
            host: "final.test", port: 2203, fingerprint: "SHA256:abc123")
        XCTAssertTrue(key.contains("final.test"))
        XCTAssertTrue(key.contains("2203"))
        XCTAssertTrue(key.contains("SHA256:abc123"))
    }

    func testLsofListensOnPortParsing() {
        let text = """
        COMMAND   PID USER   FD   TYPE            DEVICE SIZE/OFF NODE NAME
        ssh     4242 user    6u  IPv4 0x700001a2b3c4      0t0  TCP 127.0.0.1:49152 (LISTEN)
        ssh     4242 user    7u  IPv6 0x700001a2b5d6      0t0  TCP [::1]:49153 (LISTEN)
        """
        XCTAssertTrue(SystemSSHChainScan.lsofListensOnPort(text: text, port: 49152))
        XCTAssertTrue(SystemSSHChainScan.lsofListensOnPort(text: text, port: 49153))
        XCTAssertFalse(SystemSSHChainScan.lsofListensOnPort(text: text, port: 49154))
        XCTAssertFalse(SystemSSHChainScan.lsofListensOnPort(text: "", port: 49152))
    }

    func testChainRequiresExplicitHopIdentityForNonAgentSessions() async throws {
        // 跳板未显式配置 IdentityFile 且会话为私钥认证：必须明确报错，不扫描、不建隧道、不直连回退。
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-chain-feasibility-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let configPath = root.appendingPathComponent("ssh_config.isolated").path
        try """
        Host bastion
            HostName 10.0.0.9
            Port 2222

        Host final.test
            HostName 10.0.0.3
            Port 2203
            ProxyJump jumpuser@bastion
        """.write(toFile: configPath, atomically: true, encoding: .utf8)
        let previous = ProcessInfo.processInfo.environment[Self.envKey]
        setOptInEnv(configPath)
        defer { setOptInEnv(previous) }
        let cfg = SSHConfig(host: "final.test", user: "app",
                            authMethod: .privateKey(path: "/tmp/mx-nonexistent-key", passphrase: nil))
        do {
            _ = try await SystemSSHSupport.prepareGroupedHostKeysInternal(config: cfg, confirmation: { _ in true })
            XCTFail("跳板无显式身份且非 agent 认证时必须明确报错")
        } catch let error as SSHError {
            guard case .connectFailed(let message) = error else {
                return XCTFail("应报 connectFailed，实际 \(error)")
            }
            XCTAssertTrue(message.contains("IdentityFile"), message)
        }
    }

    // MARK: - 集成：隔离回环双 sshd

    private struct Fixture {
        let root: URL
        let bastionPort: UInt16
        let finalPort: UInt16
        let clientKeyPath: String
        let configPath: String
        let bastionFingerprint: String
        let finalFingerprint: String
        let processes: [Process]

        func path(_ name: String) -> String { root.appendingPathComponent(name).path }

        func stop() {
            for process in processes where process.isRunning { process.terminate() }
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func startFixture() throws -> Fixture {
        guard ["/usr/sbin/sshd", "/usr/bin/ssh-keygen", "/usr/bin/ssh", "/usr/bin/ssh-keyscan"]
                .allSatisfy({ FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("需要隔离 sshd/ssh 工具")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("mx-chain-scan-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        func path(_ name: String) -> String { root.appendingPathComponent(name).path }
        for name in ["host_bastion", "host_final", "id_ed25519"] {
            let result = try run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", path(name)])
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let pub = try String(contentsOfFile: path("id_ed25519.pub"), encoding: .utf8)
        try pub.write(toFile: path("authorized_keys"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path("authorized_keys"))
        let bastionPort = try unusedPort()
        let finalPort = try unusedPort()
        func startSSHD(_ listenPort: UInt16, hostKey: String, pidFile: String) throws -> Process {
            let cfg = """
            ListenAddress 127.0.0.1
            Port \(listenPort)
            HostKey "\(path(hostKey))"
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
        let processes = [
            try startSSHD(bastionPort, hostKey: "host_bastion", pidFile: "sshd_bastion.pid"),
            try startSSHD(finalPort, hostKey: "host_final", pidFile: "sshd_final.pid"),
        ]
        func sshdFingerprint(hostKeyFile: String) throws -> String {
            let result = try run("/usr/bin/ssh-keygen", ["-lf", path(hostKeyFile)])
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.split(whereSeparator: { $0 == " " }).dropFirst().first.map(String.init) ?? ""
        }
        let bastionFingerprint = try sshdFingerprint(hostKeyFile: "host_bastion")
        let finalFingerprint = try sshdFingerprint(hostKeyFile: "host_final")
        let configPath = path("ssh_config.isolated")
        let text = """
        Host bastion
            HostName 127.0.0.1
            Port \(bastionPort)
            User \(NSUserName())
            IdentityFile \(path("id_ed25519"))

        Host final.test
            HostName 127.0.0.1
            Port \(finalPort)
            User \(NSUserName())
            IdentityFile \(path("id_ed25519"))
            ProxyJump \(NSUserName())@bastion
        """
        try text.write(toFile: configPath, atomically: true, encoding: .utf8)
        return Fixture(root: root, bastionPort: bastionPort, finalPort: finalPort,
                       clientKeyPath: path("id_ed25519"), configPath: configPath,
                       bastionFingerprint: bastionFingerprint, finalFingerprint: finalFingerprint,
                       processes: processes)
    }

    private func isolatedConfig(_ fixture: Fixture, finalHostName: String, finalPort: UInt16) throws -> String {
        let text = """
        Host bastion
            HostName 127.0.0.1
            Port \(fixture.bastionPort)
            User \(NSUserName())
            IdentityFile \(fixture.clientKeyPath)

        Host final.test
            HostName \(finalHostName)
            Port \(finalPort)
            User \(NSUserName())
            IdentityFile \(fixture.clientKeyPath)
            ProxyJump \(NSUserName())@bastion
        """
        let url = fixture.root.appendingPathComponent("ssh_config_variant-\(finalHostName)-\(finalPort)")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    func testChainScanFetchesFinalKeyViaConfirmedBastionTunnel() async throws {
        let fixture = try startFixture()
        defer {
            fixture.stop()
            SSHConfigOptInState.shared.clear()
        }
        let previous = ProcessInfo.processInfo.environment[Self.envKey]
        setOptInEnv(fixture.configPath)
        defer { setOptInEnv(previous) }

        // 预期密钥：预先直扫两个隔离 sshd（仅测试断言用，产品代码不会直连最终目标）。
        let bastionKeys = try await SystemSSHSupport.fetchHostKeys(host: "127.0.0.1", port: fixture.bastionPort)
        let finalKeys = try await SystemSSHSupport.fetchHostKeys(host: "127.0.0.1", port: fixture.finalPort)
        XCTAssertEqual(bastionKeys.first?.fingerprint, fixture.bastionFingerprint)
        XCTAssertEqual(finalKeys.first?.fingerprint, fixture.finalFingerprint)

        let knownHostsBefore = temporaryFileCount(prefix: "macxterm-known-hosts-")
        let tunnelBefore = temporaryFileCount(prefix: "MacXtermSSHTunnel-")
        let cfg = SSHConfig(host: "final.test", port: 22, user: "fallback",
                            authMethod: .privateKey(path: fixture.clientKeyPath, passphrase: nil), timeout: 8)
        var observations: [SSHHostKeyScanObservation] = []
        var hops: [SystemSSHSupport.SystemSSHHostKeyConfirmationHop] = []
        let material = try await SystemSSHSupport.prepareGroupedHostKeysInternal(
            config: cfg,
            authPlan: .rsaPrivateKey(path: fixture.clientKeyPath),
            confirmation: { hop in hops.append(hop); return true },
            scanObserver: { observations.append($0) })
        defer { SystemSSHSupport.cleanupHostKeyMaterial(material) }

        // 观察器：第一跳直扫跳板；第二跳起仅连接回环隧道端口，绝不直连最终目标。
        XCTAssertEqual(observations.count, 2)
        XCTAssertEqual(observations[0].role, .jump)
        XCTAssertFalse(observations[0].viaTunnel)
        XCTAssertEqual(observations[0].realPort, fixture.bastionPort)
        XCTAssertEqual(observations[0].dialHost, "127.0.0.1")
        XCTAssertEqual(observations[0].dialPort, fixture.bastionPort)
        XCTAssertEqual(observations[1].role, .finalTarget)
        XCTAssertTrue(observations[1].viaTunnel)
        XCTAssertEqual(observations[1].dialHost, "127.0.0.1")
        XCTAssertEqual(observations[1].tunnelLocalPort, observations[1].dialPort)
        XCTAssertNotEqual(observations[1].dialPort, fixture.finalPort, "最终目标端口不得被直拨")
        for observation in observations where !observation.viaTunnel {
            XCTAssertNotEqual(observation.realPort, fixture.finalPort, "最终目标不得出现直扫路径")
        }

        // 逐跳确认：跳板在前、最终目标最后；密钥与各自 sshd 一致。
        XCTAssertEqual(hops.count, 2)
        XCTAssertEqual(hops[0].role, .jump)
        XCTAssertEqual(hops[0].keys.first?.fingerprint, fixture.bastionFingerprint)
        XCTAssertEqual(hops[1].role, .finalTarget)
        XCTAssertEqual(hops[1].keys.first?.fingerprint, fixture.finalFingerprint)

        // 返回顺序保留 entries.first = 最终目标（SFTP 共用路径假设）。
        XCTAssertEqual(material.entries.count, 2)
        XCTAssertEqual(material.entries[0].port, fixture.finalPort)
        XCTAssertEqual(material.entries[1].port, fixture.bastionPort)
        XCTAssertEqual(material.entries[0].keys.first?.fingerprint, fixture.finalFingerprint)

        // known_hosts 含两跳条目；清理后无任何临时文件残留。
        let knownHostsText = try String(contentsOf: material.knownHostsURL, encoding: .utf8)
        XCTAssertTrue(knownHostsText.contains("[127.0.0.1]:\(fixture.bastionPort)"))
        XCTAssertTrue(knownHostsText.contains("[127.0.0.1]:\(fixture.finalPort)"))
        let tempConfigPath = try XCTUnwrap(material.tempConfigURL).path
        let knownHostsPath = material.knownHostsURL.path
        SystemSSHSupport.cleanupHostKeyMaterial(material)
        XCTAssertFalse(FileManager.default.fileExists(atPath: knownHostsPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempConfigPath))
        XCTAssertEqual(temporaryFileCount(prefix: "macxterm-known-hosts-"), knownHostsBefore)
        XCTAssertEqual(temporaryFileCount(prefix: "MacXtermSSHTunnel-"), tunnelBefore)
    }

    func testChainScanRejectionAtFirstHopStopsAndCleansUp() async throws {
        let fixture = try startFixture()
        defer {
            fixture.stop()
            SSHConfigOptInState.shared.clear()
        }
        let previous = ProcessInfo.processInfo.environment[Self.envKey]
        setOptInEnv(fixture.configPath)
        defer { setOptInEnv(previous) }
        let knownHostsBefore = temporaryFileCount(prefix: "macxterm-known-hosts-")
        let tunnelBefore = temporaryFileCount(prefix: "MacXtermSSHTunnel-")
        let cfg = SSHConfig(host: "final.test", port: 22, user: "fallback",
                            authMethod: .privateKey(path: fixture.clientKeyPath, passphrase: nil), timeout: 8)

        // confirmation 拒绝第一跳：立即停止，不再扫描最终目标。
        var confirmations = 0
        var observations: [SSHHostKeyScanObservation] = []
        do {
            _ = try await SystemSSHSupport.prepareGroupedHostKeysInternal(
                config: cfg, authPlan: .rsaPrivateKey(path: fixture.clientKeyPath),
                confirmation: { _ in confirmations += 1; return false },
                scanObserver: { observations.append($0) })
            XCTFail("第一跳被拒绝时必须抛 hostKeyRejected")
        } catch let error as SSHError {
            XCTAssertEqual(error, .hostKeyRejected)
        }
        XCTAssertEqual(confirmations, 1, "拒绝后不得继续后续跳")
        XCTAssertEqual(observations.count, 1, "拒绝后不得继续扫描或建隧道")

        // keySelection 拒绝路径：同样立即停止并清理。
        var observations2: [SSHHostKeyScanObservation] = []
        do {
            _ = try await SystemSSHSupport.prepareGroupedHostKeysInternal(
                config: cfg, authPlan: .rsaPrivateKey(path: fixture.clientKeyPath),
                confirmation: { _ in true },
                keySelection: { (_: String, _: UInt16, _: [HostKeyLine]) throws -> [HostKeyLine] in
                    throw SSHError.hostKeyRejected
                },
                scanObserver: { observations2.append($0) })
            XCTFail("keySelection 拒绝时必须抛 hostKeyRejected")
        } catch let error as SSHError {
            XCTAssertEqual(error, .hostKeyRejected)
        }
        XCTAssertEqual(observations2.count, 1)
        XCTAssertEqual(temporaryFileCount(prefix: "macxterm-known-hosts-"), knownHostsBefore,
                       "拒绝后临时 known_hosts 必须清理")
        XCTAssertEqual(temporaryFileCount(prefix: "MacXtermSSHTunnel-"), tunnelBefore,
                       "拒绝后不得残留隧道配置")
    }

    func testChainScanRejectionAtFinalHopCleansUpTunnel() async throws {
        let fixture = try startFixture()
        defer {
            fixture.stop()
            SSHConfigOptInState.shared.clear()
        }
        let previous = ProcessInfo.processInfo.environment[Self.envKey]
        setOptInEnv(fixture.configPath)
        defer { setOptInEnv(previous) }
        let knownHostsBefore = temporaryFileCount(prefix: "macxterm-known-hosts-")
        let tunnelBefore = temporaryFileCount(prefix: "MacXtermSSHTunnel-")
        let cfg = SSHConfig(host: "final.test", port: 22, user: "fallback",
                            authMethod: .privateKey(path: fixture.clientKeyPath, passphrase: nil), timeout: 8)
        var observations: [SSHHostKeyScanObservation] = []
        do {
            _ = try await SystemSSHSupport.prepareGroupedHostKeysInternal(
                config: cfg, authPlan: .rsaPrivateKey(path: fixture.clientKeyPath),
                confirmation: { hop in hop.role == .jump },
                scanObserver: { observations.append($0) })
            XCTFail("最终目标被拒绝时必须抛 hostKeyRejected")
        } catch let error as SSHError {
            XCTAssertEqual(error, .hostKeyRejected)
        }
        XCTAssertEqual(observations.count, 2)
        let tunnelObservation = try XCTUnwrap(observations.first { $0.viaTunnel })
        // 隧道子进程已终止：本地端口不再可连接，隧道配置目录已删除。
        XCTAssertFalse(loopbackPortAccepts(port: tunnelObservation.dialPort),
                       "拒绝后隧道端口必须不再监听")
        XCTAssertEqual(temporaryFileCount(prefix: "macxterm-known-hosts-"), knownHostsBefore)
        XCTAssertEqual(temporaryFileCount(prefix: "MacXtermSSHTunnel-"), tunnelBefore)
    }

    /// 绑定回环端口但不监听：保留端口号，任何连接尝试都会被拒绝；
    /// 用于在不离开回环、不依赖真实网络的前提下模拟"最终目标不可达"。调用方负责关闭返回的 fd。
    private func reserveLoopbackPort() throws -> (port: UInt16, fd: Int32) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("cannot create socket") }
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                               sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
                               sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            throw XCTSkip("cannot bind reserved port")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        guard got == 0 else {
            Darwin.close(fd)
            throw XCTSkip("cannot resolve reserved port")
        }
        // 刻意不 listen：fd 保持到测试结束，确保端口号不被其他进程抢占。
        return (UInt16(bigEndian: actual.sin_port), fd)
    }

    func testChainScanUnreachableFinalNeverFallsBackToDirectScan() async throws {
        let fixture = try startFixture()
        defer {
            fixture.stop()
            SSHConfigOptInState.shared.clear()
        }
        // 用回环保留端口模拟"最终目标不可达"：绑定但不监听，连接一律被拒；不离开回环。
        // 跳板仍是真实隔离 sshd：隧道可建立，但隧道内取不到最终目标密钥，必须报错而非直连回退。
        let reserved = try reserveLoopbackPort()
        defer { Darwin.close(reserved.fd) }
        let variantPath = try isolatedConfig(fixture, finalHostName: "127.0.0.1", finalPort: reserved.port)
        let previous = ProcessInfo.processInfo.environment[Self.envKey]
        setOptInEnv(variantPath)
        defer { setOptInEnv(previous) }
        let knownHostsBefore = temporaryFileCount(prefix: "macxterm-known-hosts-")
        let tunnelBefore = temporaryFileCount(prefix: "MacXtermSSHTunnel-")
        let cfg = SSHConfig(host: "final.test", port: 22, user: "fallback",
                            authMethod: .privateKey(path: fixture.clientKeyPath, passphrase: nil), timeout: 3)
        var observations: [SSHHostKeyScanObservation] = []
        do {
            _ = try await SystemSSHSupport.prepareGroupedHostKeysInternal(
                config: cfg, authPlan: .rsaPrivateKey(path: fixture.clientKeyPath),
                confirmation: { _ in true },
                scanObserver: { observations.append($0) })
            XCTFail("最终目标经链不可达时必须报错，不得静默成功")
        } catch {
            // 预期失败：隧道内 keyscan 拿不到最终目标密钥。
        }
        // 按实际端口断言：第一跳直扫跳板；最终目标只经回环隧道拨号，绝不直拨保留端口。
        XCTAssertEqual(observations.count, 2)
        XCTAssertFalse(observations[0].viaTunnel)
        XCTAssertEqual(observations[0].dialPort, fixture.bastionPort)
        XCTAssertTrue(observations[1].viaTunnel)
        XCTAssertEqual(observations[1].tunnelLocalPort, observations[1].dialPort)
        XCTAssertNotEqual(observations[1].dialPort, reserved.port, "最终目标实际端口不得被直拨")
        for observation in observations where !observation.viaTunnel {
            XCTAssertNotEqual(observation.dialPort, reserved.port, "禁止直连回退到最终目标")
        }
        XCTAssertEqual(temporaryFileCount(prefix: "macxterm-known-hosts-"), knownHostsBefore)
        XCTAssertEqual(temporaryFileCount(prefix: "MacXtermSSHTunnel-"), tunnelBefore)
    }
}