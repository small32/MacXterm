import XCTest
@testable import MacXterm

final class SSHConfigTests: XCTestCase {
    func testDefaults() {
        let config = SSHConfig(host: "10.0.0.1", user: "root")
        XCTAssertEqual(config.port, 22)
        XCTAssertEqual(config.timeout, 15)
        XCTAssertEqual(config.terminalType, "xterm-256color")
        XCTAssertEqual(config.authMethod, .custom)
        XCTAssertTrue(config.isComplete)
    }

    func testIncompleteConfig() {
        XCTAssertFalse(SSHConfig(host: "", user: "root").isComplete)
        XCTAssertFalse(SSHConfig(host: "10.0.0.1", user: "").isComplete)
        XCTAssertFalse(SSHConfig(host: "10.0.0.1", port: 0, user: "root").isComplete)
    }

    func testFromConnectionParams() {
        let conn = ConnectionParams(host: "10.0.0.1", port: 2222, user: "user")
        let config = SSHConfig(from: conn, authMethod: .password("secret"))
        XCTAssertEqual(config?.host, "10.0.0.1")
        XCTAssertEqual(config?.port, 2222)
        XCTAssertEqual(config?.user, "user")
        XCTAssertEqual(config?.authMethod, .password("secret"))
    }

    func testFromConnectionParamsDefaultsPort() {
        let conn = ConnectionParams(host: "10.0.0.1", port: 0, user: "user")
        XCTAssertEqual(SSHConfig(from: conn, authMethod: .custom)?.port, 22)
    }

    func testFromConnectionParamsRejectsEmptyHost() {
        let conn = ConnectionParams(host: "", port: 22, user: "user")
        XCTAssertNil(SSHConfig(from: conn, authMethod: .custom))
    }

    func testAuthMethodEquality() {
        XCTAssertEqual(SSHAuthMethod.password("a"), .password("a"))
        XCTAssertNotEqual(SSHAuthMethod.password("a"), .password("b"))
        XCTAssertEqual(SSHAuthMethod.privateKey(path: "/tmp/id_ed25519", passphrase: nil),
                       .privateKey(path: "/tmp/id_ed25519", passphrase: nil))
        XCTAssertNotEqual(SSHAuthMethod.privateKey(path: "/tmp/a", passphrase: "p"),
                          .privateKey(path: "/tmp/a", passphrase: nil))
    }

    func testErrorDescriptions() {
        XCTAssertNotNil(SSHError.invalidConfig("x").errorDescription)
        XCTAssertNotNil(SSHError.timeout.errorDescription)
        XCTAssertNotNil(SSHError.keyLoadFailed("x").errorDescription)
    }
}


final class SSHConfigWhitelistTests: XCTestCase {
    func testWhitelistParsesAllowedDirectivesAndIgnoresDangerousOnes() throws {
        let text = """
        # ignore comments and whole-file defaults
        Host *
            ProxyCommand /bin/sh -c 'danger'
            LocalCommand rm -rf /
            Include ~/.ssh/config.d/*

        Host jump-*.example.com
            HostName jump.internal
            User jump

        Host 10.0.0.1
            HostName real.example.com
            Port 2222
            User app
            IdentityFile /tmp/id_ed25519
            ProxyJump user@jump.example.com:2222
        """
        let sections = try SSHConfigWhitelist.parse(text)
        XCTAssertEqual(sections.count, 3)
        XCTAssertNil(sections[0].config.user)
        XCTAssertNil(sections[0].config.proxyJump)
        XCTAssertEqual(sections[2].config.port, 2222)
        XCTAssertEqual(sections[2].config.proxyJump, "user@jump.example.com:2222")

        let resolved = try SSHConfigWhitelist.resolve(host: "10.0.0.1", user: "fallback", port: 22, configText: text)
        XCTAssertEqual(resolved.host, "real.example.com")
        XCTAssertEqual(resolved.user, "app")
        XCTAssertEqual(resolved.port, 2222)
        XCTAssertEqual(resolved.identityFile, "/tmp/id_ed25519")
        XCTAssertEqual(resolved.proxyJump, "user@jump.example.com:2222")
        XCTAssertEqual(resolved.knownHostsTargets.count, 2)
        XCTAssertEqual(resolved.knownHostsTargets[1].host, "jump.example.com")
        XCTAssertEqual(resolved.knownHostsTargets[1].port, 2222)
    }

    func testWhitelistRejectsShellMetacharactersAndBadPorts() {
        XCTAssertThrowsError(try SSHConfigWhitelist.parse("Host *\n  ProxyJump user@host;rm -rf /"))
        XCTAssertThrowsError(try SSHConfigWhitelist.parse("Host *\n  HostName $(whoami)"))
        XCTAssertThrowsError(try SSHConfigWhitelist.parse("Host *\n  Port notaport"))
        XCTAssertThrowsError(try SSHConfigWhitelist.parse("Host *\n  IdentityFile /tmp/../etc/passwd"))
    }

    func testTemporarySSHConfigAndArgumentsEnforceStrictKnownHostsWithProxyJump() throws {
        let resolved = SSHResolvedTarget(host: "real.example.com", user: "app", port: 2222,
                                         identityFile: "/tmp/id_ed25519",
                                         proxyJump: "user@jump.example.com:2222")
        let fm = FileManager.default
        let known = fm.temporaryDirectory.appendingPathComponent("mx-known-" + UUID().uuidString)
        let b64 = "AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        let line = HostKeyLine(keyType: "ssh-ed25519", base64: b64,
            blob: Data(base64Encoded: b64)!, fingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        let knownURL = try SystemSSHSupport.makeTemporaryKnownHosts(entries: [
            (resolved.host, resolved.port, [line]),
            ("jump.example.com", 2222, [line]),
        ])
        defer { try? fm.removeItem(at: knownURL); try? fm.removeItem(at: known) }
        let configURL = try SSHConfigWhitelist.makeTemporaryConfig(resolved: resolved, knownHostsURL: knownURL)
        defer { SSHConfigWhitelist.removeTemporaryConfig(configURL) }
        let attrs = try fm.attributesOfItem(atPath: configURL.path)
        XCTAssertEqual(attrs[.posixPermissions] as? NSNumber, 0o600)
        let text = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(text.contains("StrictHostKeyChecking yes"))
        XCTAssertTrue(text.contains("UserKnownHostsFile \"\(knownURL.path)\"") || text.contains("UserKnownHostsFile \(knownURL.path)"))
        XCTAssertTrue(text.contains("GlobalKnownHostsFile /dev/null"))
        XCTAssertTrue(text.contains("ProxyJump user@jump.example.com:2222"))
        XCTAssertTrue(text.contains("IdentityFile /tmp/id_ed25519"))
        let knownText = try String(contentsOf: knownURL, encoding: .utf8)
        XCTAssertTrue(knownText.contains("[real.example.com]:2222"))
        XCTAssertTrue(knownText.contains("[jump.example.com]:2222"))

        let cfg = SSHConfig(host: "10.0.0.1", port: 22, user: "fallback", authMethod: .privateKey(path: "/tmp/id_x", passphrase: "p"))
        let plan = SystemSSHAuthPlan.encryptedPrivateKey(path: "/tmp/id_x", passphrase: "p")
        let args = try SystemSSHSupport.makeTerminalArguments(config: cfg, knownHostsURL: knownURL,
                                                              plan: plan, resolved: resolved, configFileURL: configURL)
        XCTAssertEqual(args[1], configURL.path)
        XCTAssertTrue(args.contains(SSHConfigWhitelist.finalHostAlias))
        XCTAssertFalse(args.contains("-F") == false)
        let sftpArgs = try SystemSSHSupport.makeSFTPArguments(config: cfg, knownHostsURL: knownURL,
                                                              plan: plan, resolved: resolved, configFileURL: configURL)
        XCTAssertEqual(sftpArgs[1], configURL.path)
        XCTAssertTrue(sftpArgs.contains(SSHConfigWhitelist.finalHostAlias))
    }
}


final class SSHConfigMultiHopTests: XCTestCase {
    func testMultiHopProxyJumpAliasesResolveAndAppearInTemporaryConfig() throws {
        let text = """
        Host jump1
            HostName 10.0.0.1
            Port 2201
            User jumpuser

        Host jump2
            HostName 10.0.0.2
            Port 2202

        Host final.test
            HostName 10.0.0.3
            Port 2203
            User app
            ProxyJump jumpuser@jump1, jumpuser@jump2
        """
        let resolved = try SSHConfigWhitelist.resolve(host: "final.test", user: "fallback", port: 22, configText: text)
        XCTAssertEqual(resolved.proxyJump, "jumpuser@jump1,jumpuser@jump2")
        XCTAssertEqual(resolved.knownHostsTargets.count, 3)
        XCTAssertEqual(resolved.knownHostsTargets[0].host, "10.0.0.3")
        XCTAssertEqual(resolved.knownHostsTargets[0].port, 2203)
        XCTAssertEqual(resolved.knownHostsTargets[1].host, "10.0.0.1")
        XCTAssertEqual(resolved.knownHostsTargets[1].port, 2201)
        XCTAssertEqual(resolved.knownHostsTargets[2].host, "10.0.0.2")
        XCTAssertEqual(resolved.knownHostsTargets[2].port, 2202)

        let b64 = "AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        let line = HostKeyLine(keyType: "ssh-ed25519", base64: b64,
                               blob: Data(base64Encoded: b64)!, fingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        let known = try SystemSSHSupport.makeTemporaryKnownHosts(entries: resolved.knownHostsTargets.map { ($0.host, $0.port, [line]) })
        defer { SystemSSHSupport.removeTemporaryKnownHosts(known) }
        let configURL = try SSHConfigWhitelist.makeTemporaryConfig(resolved: resolved, knownHostsURL: known)
        defer { SSHConfigWhitelist.removeTemporaryConfig(configURL) }
        let generated = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(generated.contains("Host jump1"))
        XCTAssertTrue(generated.contains("Host jump2"))
        XCTAssertTrue(generated.contains("ProxyJump jumpuser@jump1,jumpuser@jump2"))
        XCTAssertFalse(generated.contains("ProxyCommand"))
    }
}


final class SSHConfigNegatedHostTests: XCTestCase {
    func testNegatedHostPatternIsAcceptedForHostOnly() throws {
        let text = "Host !blocked.example.com *.example.com\n  User app\n"
        let resolved = try SSHConfigWhitelist.resolve(host: "allowed.example.com", user: "fallback", port: 22, configText: text)
        XCTAssertEqual(resolved.user, "app")
        let excluded = try SSHConfigWhitelist.resolve(host: "blocked.example.com", user: "fallback", port: 22, configText: text)
        XCTAssertEqual(excluded.user, "fallback", "否定模式应排除该主机")
        let b64 = "AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        let line = HostKeyLine(keyType: "ssh-ed25519", base64: b64,
                               blob: Data(base64Encoded: b64)!, fingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        let known = try SystemSSHSupport.makeTemporaryKnownHosts(entries: [("allowed.example.com", 22, [line])])
        defer { SystemSSHSupport.removeTemporaryKnownHosts(known) }
        let config = try SSHConfigWhitelist.makeTemporaryConfig(resolved: resolved, knownHostsURL: known)
        defer { SSHConfigWhitelist.removeTemporaryConfig(config) }
        let content = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(content.contains("Host !blocked.example.com *.example.com"))
        XCTAssertThrowsError(try SSHConfigWhitelist.parse("Host final.test\n  ProxyJump !bad"))
    }
}


final class SSHConfigPreflightTests: XCTestCase {
    private let sampleConfig = """
    # 隔离预检配置
    Host *
        ProxyCommand /bin/sh -c 'danger-marker'
        LocalCommand /bin/false
        Include /etc/passwd
        Match host *.example.com

    Host jump1
        HostName 10.0.0.1
        Port 2201
        User jumpuser

    Host jump2
        HostName 10.0.0.2
        Port 2202

    Host final.test
        HostName 10.0.0.3
        Port 2203
        User app
        IdentityFile /tmp/mx-isolated-id
        ProxyJump jumpuser@jump1, jumpuser@jump2
        StrictHostKeyChecking no
        UserKnownHostsFile /tmp/user-known-hosts-marker

    Host *
        Port 22
        User nobody
    """

    private func makeTempConfig(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-r13-preflight-" + UUID().uuidString + ".config")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testPreflightResolvesFinalJumpChainStrictTargetsAndDangerousSummary() throws {
        let url = try makeTempConfig(sampleConfig)
        defer { try? FileManager.default.removeItem(at: url) }
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path))

        let result = try SSHConfigPreflight.check(configURL: url)
        XCTAssertEqual(result.inputHost, "final.test")
        XCTAssertEqual(result.finalHost, "10.0.0.3")
        XCTAssertEqual(result.finalUser, "app")
        XCTAssertEqual(result.finalPort, 2203)
        XCTAssertEqual(result.identityFile, "/tmp/mx-isolated-id")
        XCTAssertEqual(result.jumpChain.count, 2)
        XCTAssertEqual(result.jumpChain[0].alias, "jump1")
        XCTAssertEqual(result.jumpChain[0].host, "10.0.0.1")
        XCTAssertEqual(result.jumpChain[0].port, 2201)
        XCTAssertEqual(result.jumpChain[0].user, "jumpuser")
        XCTAssertEqual(result.jumpChain[1].alias, "jump2")
        XCTAssertEqual(result.jumpChain[1].knownHostsPattern, "[10.0.0.2]:2202")
        XCTAssertEqual(result.knownHostsPatterns, ["[10.0.0.3]:2203", "[10.0.0.1]:2201", "[10.0.0.2]:2202"])

        let dangerous = result.dangerousIgnoredDirectives.map(\.keyword)
        XCTAssertTrue(dangerous.contains("proxycommand"))
        XCTAssertTrue(dangerous.contains("localcommand"))
        XCTAssertTrue(dangerous.contains("include"))
        XCTAssertTrue(dangerous.contains("match"))
        XCTAssertTrue(dangerous.contains("stricthostkeychecking"))
        XCTAssertTrue(dangerous.contains("userknownhostsfile"))
        let report = result.reportText
        XCTAssertTrue(report.contains("ProxyJump 跳链: 2 跳"))
        XCTAssertTrue(report.contains("[10.0.0.3]:2203"))
        XCTAssertTrue(report.contains("第 3 行 proxycommand"))
        XCTAssertFalse(report.contains("danger-marker"), "摘要不得回显被忽略指令的值")
        XCTAssertFalse(report.contains("/tmp/user-known-hosts-marker"))
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path))
        XCTAssertEqual(after, before, "预检不得写入任何文件")
    }

    func testPreflightCLIAndIsolatedPathChecks() throws {
        let url = try makeTempConfig(sampleConfig)
        defer { try? FileManager.default.removeItem(at: url) }
        let symlink = url.deletingLastPathComponent()
            .appendingPathComponent("mx-r13-link-" + UUID().uuidString + ".config")
        try FileManager.default.createSymbolicLink(atPath: symlink.path, withDestinationPath: url.path)
        defer { try? FileManager.default.removeItem(at: symlink) }

        let usage = SSHConfigPreflight.run(arguments: ["MacXterm", "ssh-config", url.path])
        XCTAssertEqual(usage.status, 2)
        XCTAssertTrue(usage.stderr.contains("--check"))

        let ok = SSHConfigPreflight.run(arguments: ["MacXterm", "ssh-config", url.path, "--check"])
        XCTAssertEqual(ok.status, 0, ok.stderr)
        XCTAssertEqual(ok.stderr, "")
        XCTAssertTrue(ok.stdout.contains("最终目标: Host=10.0.0.3 User=app Port=2203"))

        let explicit = SSHConfigPreflight.run(arguments: [
            "MacXterm", "ssh-config", url.path, "--check",
            "--host=final.test", "--user=cliuser", "--port=2222",
        ])
        XCTAssertEqual(explicit.status, 0)
        XCTAssertTrue(explicit.stdout.contains("输入目标: Host=final.test User=cliuser Port=2222"))

        let linked = SSHConfigPreflight.run(arguments: ["MacXterm", "ssh-config", symlink.path, "--check"])
        XCTAssertEqual(linked.status, 1)
        XCTAssertTrue(linked.stderr.contains("符号链接"))

        let badPort = SSHConfigPreflight.run(arguments: ["MacXterm", "ssh-config", url.path, "--check", "--port", "abc"])
        XCTAssertEqual(badPort.status, 2)
        XCTAssertTrue(badPort.stderr.contains("端口无效"))
    }
}


final class SSHConfigOptInStatusTests: XCTestCase {
    func testPureSwiftNoticeUsesEnvironmentOnlyAndIsQueryable() {
        let previous = ProcessInfo.processInfo.environment["MACXTERM_SSH_CONFIG"]
        let state = SSHConfigOptInState.shared
        defer {
            state.clear()
            if let previous { setenv("MACXTERM_SSH_CONFIG", previous, 1) } else { unsetenv("MACXTERM_SSH_CONFIG") }
        }
        let isolatedPath = "/tmp/mx-r13-nonexistent-isolated-config"
        unsetenv("MACXTERM_SSH_CONFIG")
        XCTAssertEqual(SSHConfigOptInStatus.detectForPureSwift(), .inactive)
        XCTAssertNil(SSHConfigOptInStatus.inactive.statusBarHint)

        setenv("MACXTERM_SSH_CONFIG", isolatedPath, 1)
        let detected = SSHConfigOptInStatus.detectForPureSwift()
        XCTAssertEqual(detected, .ignoredByPureSwift(SSHConfigOptInNotice(configPath: isolatedPath)))
        let hint = try? XCTUnwrap(detected.statusBarHint)
        XCTAssertTrue(hint?.contains("MACXTERM_SSH_CONFIG") ?? false)
        XCTAssertTrue(hint?.contains("不会读取该配置") ?? false)
        XCTAssertTrue(hint?.contains(isolatedPath) ?? false)

        state.recordPureSwiftSession(environment: ["MACXTERM_SSH_CONFIG": isolatedPath])
        XCTAssertEqual(state.current, detected)
        XCTAssertEqual(state.current.statusBarHint, hint)
        state.clearPureSwiftIfCurrent()
        XCTAssertEqual(state.current, .inactive)

        state.recordPureSwiftSession(environment: ["MACXTERM_SSH_CONFIG": isolatedPath])
        state.recordSystemSSHSession(configPath: isolatedPath)
        XCTAssertEqual(state.current, .appliedToSystemSSH(configPath: isolatedPath))
        XCTAssertTrue(state.current.statusBarHint?.contains("白名单配置") ?? false)
        state.recordSystemSSHSession(configPath: nil)
        XCTAssertEqual(state.current, .inactive)
    }
}
