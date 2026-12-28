import XCTest
import Foundation
import Darwin
@testable import MacXterm

final class SystemSSHTests: XCTestCase {
    private var tempDirectory: URL!
    private let sshKeygenURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-systemssh-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    @discardableResult
    private func generateKey(name: String, type: String, passphrase: String = "", bits: Int? = nil, cipher: String? = nil) throws -> URL {
        guard FileManager.default.isExecutableFile(atPath: sshKeygenURL.path) else {
            throw XCTSkip("ssh-keygen 不可用")
        }
        let url = tempDirectory.appendingPathComponent(name)
        var arguments = ["-q", "-t", type]
        if let bits { arguments += ["-b", String(bits)] }
        if let cipher { arguments += ["-Z", cipher] }
        arguments += ["-N", passphrase, "-f", url.path, "-C", "test@macxterm"]
        let process = Process()
        process.executableURL = sshKeygenURL
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = tempDirectory.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
        } catch {
            throw XCTSkip("无法启动 ssh-keygen: \(error)")
        }
        process.waitUntilExit()
        let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw XCTSkip("ssh-keygen 无法生成测试密钥（状态码 \(process.terminationStatus)）: \(message)")
        }
        return url
    }

    private func makeHostKeyLine(privateKeyURL: URL) throws -> HostKeyLine {
        let publicKeyURL = URL(fileURLWithPath: privateKeyURL.path + ".pub")
        let text = try String(contentsOf: publicKeyURL, encoding: .utf8)
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }).map(String.init)
        guard parts.count >= 2 else { throw XCTSkip("ssh-keygen 公钥格式异常") }
        let lines = SystemSSHSupport.parseHostKeyLines("[test-host]:2222 \(parts[0]) \(parts[1])\n")
        return try XCTUnwrap(lines.first, "无法解析 ssh-keygen 生成的公钥")
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    // MARK: - 认证路径判定

    func testRequiresSystemSSHClassification() throws {
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.password("secret")))
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.custom))
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.sshAgent), "ssh-agent 已接入纯 Swift 自定义签名器")

        let rsa = try generateKey(name: "id_rsa", type: "rsa", bits: 2048)
        let ed25519 = try generateKey(name: "id_ed25519", type: "ed25519")
        let ecdsa = try generateKey(name: "id_ecdsa", type: "ecdsa")
        let encryptedEd25519 = try generateKey(name: "id_ed25519_enc", type: "ed25519", passphrase: "ed-passphrase")
        let encryptedRSA = try generateKey(name: "id_rsa_enc", type: "rsa", passphrase: "rsa-passphrase", bits: 2048)
        // 本机 ssh-keygen -Z 可生成、纯 Swift 尚未实现的 AEAD cipher：仍需系统 ssh 回退 + askpass。
        let unsupportedCiphers = ["chacha20-poly1305@openssh.com"]
        var unsupportedKeys: [(cipher: String, url: URL)] = []
        for cipher in unsupportedCiphers {
            let url = try generateKey(name: "id_ecdsa_unsupported_\(cipher)", type: "ecdsa", passphrase: "unsupported-passphrase", cipher: cipher)
            unsupportedKeys.append((cipher, url))
        }
        // 纯 Swift 新支持的 cipher（aes256-ctr 由默认加密的 encryptedEd25519/encryptedRSA 覆盖）。
        let newCiphers = ["aes128-ctr", "aes192-ctr", "aes128-cbc", "aes192-cbc", "aes256-cbc",
                          "3des-cbc", "aes128-gcm@openssh.com", "aes256-gcm@openssh.com"]
        var supportedKeys: [(cipher: String, url: URL)] = []
        for cipher in newCiphers {
            let url = try generateKey(name: "id_ed25519_\(cipher)", type: "ed25519", passphrase: "new-cipher-passphrase", cipher: cipher)
            supportedKeys.append((cipher, url))
        }
        let encryptedCBC = unsupportedKeys[0].url

        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: rsa.path, passphrase: nil)), "明文 RSA 走纯 Swift 自定义签名器")
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: rsa.path, passphrase: "ignored")), "明文 RSA 忽略多余口令仍走纯 Swift")
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: ed25519.path, passphrase: nil)), "明文 Ed25519 保持 NIOSSH")
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: ecdsa.path, passphrase: nil)), "明文 ECDSA 保持 NIOSSH")
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: encryptedEd25519.path, passphrase: "ed-passphrase")), "bcrypt Ed25519 已由纯 Swift 解密")
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: encryptedRSA.path, passphrase: "rsa-passphrase")), "bcrypt RSA 已由纯 Swift 解密并签名")
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: encryptedEd25519.path, passphrase: "wrong-passphrase")), "口令错误不回退系统 ssh，直接报错")
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: encryptedEd25519.path, passphrase: nil)), "加密私钥无口令时不切换路径")
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: encryptedEd25519.path, passphrase: "")), "空口令不切换路径")

        for item in supportedKeys {
            let correct = SSHAuthMethod.privateKey(path: item.url.path, passphrase: "new-cipher-passphrase")
            XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(correct), "\(item.cipher) 已由纯 Swift 解密，不应回退系统 ssh")
            XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: correct), "\(item.cipher) 正确口令走纯 Swift")
            XCTAssertEqual(try OpenSSHKey.parse(path: item.url.path, passphrase: "new-cipher-passphrase").algorithm, .ed25519)
            for wrong in ["wrong-passphrase", "", nil] as [String?] {
                let method = SSHAuthMethod.privateKey(path: item.url.path, passphrase: wrong)
                XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(method), "\(item.cipher) 错误/缺失口令不得回退系统 ssh")
                XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: method), "\(item.cipher) 错误/缺失口令交由纯 Swift 直接报错")
                XCTAssertThrowsError(try OpenSSHKey.parse(path: item.url.path, passphrase: wrong)) { error in
                    guard case SSHError.keyLoadFailed(let message) = error else {
                        XCTFail("\(item.cipher) 应抛 keyLoadFailed，实际: \(error)")
                        return
                    }
                    if let wrong, !wrong.isEmpty {
                        XCTAssertTrue(message.contains("口令") && (message.contains("错误") || message.contains("不正确")),
                                      "\(item.cipher) 错误口令应明确报错，实际: \(message)")
                    } else {
                        XCTAssertTrue(message.contains("需要提供口令"), "\(item.cipher) 缺失口令应明确提示，实际: \(message)")
                    }
                    XCTAssertFalse(message.contains("暂不支持") || message.contains("未实现"), "\(item.cipher) 不应被误判为未实现: \(message)")
                }
            }
        }

        for item in unsupportedKeys {
            let method = SSHAuthMethod.privateKey(path: item.url.path, passphrase: "unsupported-passphrase")
            XCTAssertTrue(SystemSSHSupport.requiresSystemSSH(method), "\(item.cipher) 尚未由纯 Swift 实现，带口令时回退系统 ssh")
            XCTAssertEqual(SystemSSHSupport.systemSSHAuthentication(for: method),
                           .encryptedPrivateKey(path: item.url.path, passphrase: "unsupported-passphrase"))
            XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: item.url.path, passphrase: nil)),
                           "\(item.cipher) 无口令时不切换路径")
            XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: item.url.path, passphrase: "")),
                           "\(item.cipher) 空口令时不切换路径")
            XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: item.url.path, passphrase: nil)))
            XCTAssertThrowsError(try OpenSSHKey.parse(path: item.url.path, passphrase: "unsupported-passphrase")) { error in
                guard case SSHError.keyLoadFailed(let message) = error else {
                    XCTFail("\(item.cipher) 应抛 keyLoadFailed，实际: \(error)")
                    return
                }
                XCTAssertTrue(message.contains("暂不支持") && message.contains("bcrypt") && message.contains(item.cipher),
                              "\(item.cipher) 纯 Swift 应明确报告暂不支持，实际: \(message)")
            }
        }

        let missing = tempDirectory.appendingPathComponent("does-not-exist").path
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: missing, passphrase: nil)), "其他解析错误交回 NIOSSH 路径原样抛出")
        XCTAssertThrowsError(try OpenSSHKey.parse(path: missing)) { error in
            guard case SSHError.keyLoadFailed = error else {
                return XCTFail("缺文件应抛 keyLoadFailed，实际: \(error)")
            }
        }

        XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .sshAgent))
        XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .password("secret")))
        XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .custom))
        XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: rsa.path, passphrase: nil)))
        XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: encryptedEd25519.path, passphrase: "ed-passphrase")))
        XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: encryptedRSA.path, passphrase: "rsa-passphrase")))
        XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: encryptedEd25519.path, passphrase: "wrong-passphrase")))
        XCTAssertEqual(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: encryptedCBC.path, passphrase: "unsupported-passphrase")),
                       .encryptedPrivateKey(path: encryptedCBC.path, passphrase: "unsupported-passphrase"))
        let plan = SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: encryptedCBC.path, passphrase: "unsupported-passphrase"))
        XCTAssertEqual(plan?.keyPath, encryptedCBC.path)
        XCTAssertEqual(plan?.needsAskpass, true)
        XCTAssertEqual(plan?.passphrase, "unsupported-passphrase")
        XCTAssertEqual(SystemSSHAuthPlan.rsaPrivateKey(path: rsa.path).needsAskpass, false)
        XCTAssertEqual(SystemSSHAuthPlan.agent.needsAskpass, false)

        XCTAssertThrowsError(try OpenSSHKey.parse(path: encryptedEd25519.path, passphrase: "wrong-passphrase")) { error in
            guard case SSHError.keyLoadFailed(let message) = error else {
                return XCTFail("错误口令应抛 keyLoadFailed，实际: \(error)")
            }
            XCTAssertTrue(message.contains("口令"), "错误口令应给出明确中文提示，实际: \(message)")
        }
    }

    // MARK: - 主机密钥与 known_hosts

    func testKnownHostsFormattingAndPermissions() throws {
        let ed25519 = try generateKey(name: "known_ed25519", type: "ed25519")
        let rsa = try generateKey(name: "known_rsa", type: "rsa", bits: 2048)
        let edLine = try makeHostKeyLine(privateKeyURL: ed25519)
        let rsaLine = try makeHostKeyLine(privateKeyURL: rsa)

        XCTAssertEqual(SystemSSHSupport.knownHostsHostPattern(host: "example.com", port: 22), "example.com")
        XCTAssertEqual(SystemSSHSupport.knownHostsHostPattern(host: "example.com", port: 2222), "[example.com]:2222")
        XCTAssertEqual(SystemSSHSupport.knownHostsHostPattern(host: "2001:db8::1", port: 22), "2001:db8::1")
        XCTAssertEqual(SystemSSHSupport.knownHostsHostPattern(host: "2001:db8::1", port: 2222), "[2001:db8::1]:2222")
        XCTAssertEqual(SystemSSHSupport.knownHostsHostPattern(host: "::1", port: 22), "::1")
        XCTAssertEqual(SystemSSHSupport.knownHostsHostPattern(host: "::1", port: 2222), "[::1]:2222")
        XCTAssertEqual(SystemSSHSupport.knownHostsHostPattern(host: "[2001:db8::1]", port: 2222), "[2001:db8::1]:2222")
        XCTAssertEqual(SystemSSHSupport.knownHostsHostPattern(host: "[2001:db8::1]", port: 22), "2001:db8::1")

        let cases: [(host: String, port: UInt16, pattern: String)] = [
            ("example.com", 22, "example.com"),
            ("example.com", 2222, "[example.com]:2222"),
            ("2001:db8::1", 22, "2001:db8::1"),
            ("2001:db8::1", 2222, "[2001:db8::1]:2222"),
            ("::1", 2222, "[::1]:2222"),
        ]
        for item in cases {
            let url = try SystemSSHSupport.makeTemporaryKnownHosts(hostKeys: [edLine], host: item.host, port: item.port)
            addTeardownBlock { SystemSSHSupport.removeTemporaryKnownHosts(url) }
            XCTAssertTrue(url.path.contains("macxterm-known-hosts-"))
            let content = try String(contentsOf: url, encoding: .utf8)
            XCTAssertEqual(content, "\(item.pattern) ssh-ed25519 \(edLine.base64)\n")
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(permissions, 0o600, "临时 known_hosts 必须为 0600")
            SystemSSHSupport.removeTemporaryKnownHosts(url)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }

        let multiple = try SystemSSHSupport.makeTemporaryKnownHosts(hostKeys: [edLine, rsaLine], host: "2001:db8::1", port: 2222)
        addTeardownBlock { SystemSSHSupport.removeTemporaryKnownHosts(multiple) }
        let content = try String(contentsOf: multiple, encoding: .utf8)
        XCTAssertEqual(content,
                       "[2001:db8::1]:2222 ssh-ed25519 \(edLine.base64)\n[2001:db8::1]:2222 ssh-rsa \(rsaLine.base64)\n")

        XCTAssertThrowsError(try SystemSSHSupport.makeTemporaryKnownHosts(hostKeys: [], host: "example.com", port: 22))
        XCTAssertThrowsError(try SystemSSHSupport.makeTemporaryKnownHosts(hostKeys: [edLine], host: "bad host", port: 22))
    }

    // MARK: - 参数与环境

    func testTerminalArgumentConstruction() throws {
        let ed25519 = try generateKey(name: "args_ed25519", type: "ed25519")
        let line = try makeHostKeyLine(privateKeyURL: ed25519)
        let knownHosts = try SystemSSHSupport.makeTemporaryKnownHosts(hostKeys: [line], host: "example.com", port: 2222)
        addTeardownBlock { SystemSSHSupport.removeTemporaryKnownHosts(knownHosts) }

        let agentConfig = SSHConfig(host: "example.com", port: 2222, user: "alice", authMethod: .sshAgent,
                                    timeout: 12, terminalType: "xterm-256color")
        let agentArgs = try SystemSSHSupport.makeTerminalArguments(config: agentConfig, knownHostsURL: knownHosts, plan: .agent)
        XCTAssertEqual(Array(agentArgs.suffix(2)), ["--", "example.com"])
        XCTAssertEqual(value(after: "-p", in: agentArgs), "2222")
        XCTAssertEqual(value(after: "-l", in: agentArgs), "alice")
        XCTAssertEqual(value(after: "-F", in: agentArgs), "/dev/null")
        XCTAssertTrue(agentArgs.contains("-tt"))
        XCTAssertTrue(agentArgs.contains("-v"))
        XCTAssertTrue(agentArgs.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(agentArgs.contains("UserKnownHostsFile=\(knownHosts.path)"))
        XCTAssertTrue(agentArgs.contains("GlobalKnownHostsFile=/dev/null"))
        XCTAssertTrue(agentArgs.contains("UpdateHostKeys=no"))
        XCTAssertTrue(agentArgs.contains("BatchMode=yes"), "agent 无口令，必须 BatchMode")
        XCTAssertFalse(agentArgs.contains("-i"))
        XCTAssertFalse(agentArgs.contains("IdentitiesOnly=yes"))

        let rsaArgs = try SystemSSHSupport.makeTerminalArguments(config: agentConfig, knownHostsURL: knownHosts,
                                                               plan: .rsaPrivateKey(path: "/tmp/mx-test-rsa"))
        XCTAssertTrue(rsaArgs.contains("BatchMode=yes"), "明文 RSA 必须 BatchMode")
        XCTAssertEqual(value(after: "-i", in: rsaArgs), "/tmp/mx-test-rsa")
        XCTAssertTrue(rsaArgs.contains("IdentitiesOnly=yes"))
        XCTAssertEqual(Array(rsaArgs.suffix(2)), ["--", "example.com"])
        XCTAssertTrue(rsaArgs.contains("StrictHostKeyChecking=yes"))

        let secret = "unit-test-passphrase-9f3c"
        let encryptedArgs = try SystemSSHSupport.makeTerminalArguments(
            config: agentConfig, knownHostsURL: knownHosts,
            plan: .encryptedPrivateKey(path: "/tmp/mx-test-encrypted", passphrase: secret))
        XCTAssertFalse(encryptedArgs.contains { $0.contains(secret) }, "口令不得进入参数")
        XCTAssertFalse(encryptedArgs.contains { $0.contains("BatchMode") }, "有口令时不得设置 BatchMode=yes")
        XCTAssertEqual(value(after: "-i", in: encryptedArgs), "/tmp/mx-test-encrypted")
        XCTAssertTrue(encryptedArgs.contains("IdentitiesOnly=yes"))
        XCTAssertTrue(encryptedArgs.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(encryptedArgs.contains("UserKnownHostsFile=\(knownHosts.path)"))
        XCTAssertTrue(encryptedArgs.contains("GlobalKnownHostsFile=/dev/null"))
        XCTAssertTrue(encryptedArgs.contains("UpdateHostKeys=no"))
        XCTAssertEqual(Array(encryptedArgs.suffix(2)), ["--", "example.com"])
        XCTAssertFalse(encryptedArgs.contains { $0.contains("hunter2") })

        // 以 '-' 开头的主机名仍置于 -- 之后。
        let dashConfig = SSHConfig(host: "-oProxyCommand=evil.example", port: 22, user: "bob", authMethod: .sshAgent)
        let dashArgs = try SystemSSHSupport.makeTerminalArguments(config: dashConfig, knownHostsURL: knownHosts, plan: .agent)
        XCTAssertEqual(Array(dashArgs.suffix(2)), ["--", "-oProxyCommand=evil.example"])
        let dashKeyscan = SystemSSHSupport.makeKeyscanArguments(config: dashConfig)
        XCTAssertEqual(Array(dashKeyscan.suffix(2)), ["--", "-oProxyCommand=evil.example"])

        let sftpArgs = try SystemSSHSupport.makeSFTPArguments(config: agentConfig, knownHostsURL: knownHosts, plan: .agent)
        XCTAssertEqual(Array(sftpArgs.suffix(4)), ["-s", "--", "example.com", "sftp"])
        XCTAssertFalse(sftpArgs.contains("-tt"))
        XCTAssertFalse(sftpArgs.contains("-v"))
        XCTAssertTrue(sftpArgs.contains("BatchMode=yes"))
        XCTAssertTrue(sftpArgs.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(sftpArgs.contains("UserKnownHostsFile=\(knownHosts.path)"))
        let sftpEncrypted = try SystemSSHSupport.makeSFTPArguments(
            config: agentConfig, knownHostsURL: knownHosts,
            plan: .encryptedPrivateKey(path: "/tmp/mx-test-encrypted", passphrase: secret))
        XCTAssertFalse(sftpEncrypted.contains { $0.contains(secret) || $0.contains("BatchMode") })
        XCTAssertTrue(sftpEncrypted.contains("IdentitiesOnly=yes"))
    }

    func testKeyscanArgumentConstruction() {
        let config = SSHConfig(host: "example.com", port: 2222, user: "alice", timeout: 3.2)
        XCTAssertEqual(SystemSSHSupport.makeKeyscanArguments(config: config),
                       ["-p", "2222", "-T", "4", "-t", "ed25519,ecdsa,rsa", "--", "example.com"])
        let port22 = SSHConfig(host: "::1", port: 22, user: "alice", timeout: 0.1)
        XCTAssertEqual(SystemSSHSupport.makeKeyscanArguments(config: port22),
                       ["-p", "22", "-T", "1", "-t", "ed25519,ecdsa,rsa", "--", "::1"])
    }

    func testLaunchEnvironmentDropsSecretsAndBehaviorConfig() throws {
        let secret = "env-secret-passphrase"
        let config = SSHConfig(host: "example.com", port: 2222, user: "alice",
                               authMethod: .privateKey(path: "/tmp/mx-test-key", passphrase: secret),
                               timeout: 5, terminalType: "xterm-test")
        let plan = SystemSSHAuthPlan.encryptedPrivateKey(path: "/tmp/mx-test-key", passphrase: secret)
        let env = SystemSSHSupport.makeLaunchEnvironment(config: config, plan: plan)
        XCTAssertEqual(env["TERM"], "xterm-test")
        XCTAssertFalse(env.values.contains { $0.contains(secret) })
        XCTAssertFalse(env.keys.contains { $0.hasPrefix("GIT_") })
        XCTAssertNil(env["SSH_AUTH_SOCK"], "非 agent 方案不保留 SSH_AUTH_SOCK")
        for key in ["SSH_ASKPASS", "SSH_ASKPASS_REQUIRE", "MACXTERM_ASKPASS_FD", "MACXTERM_ASKPASS_SOCKET"] {
            XCTAssertNil(env[key], "无口令时不得设置 \(key)")
        }

        let agentEnv = SystemSSHSupport.makeLaunchEnvironment(config: config, plan: .agent)
        if let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !socket.isEmpty {
            XCTAssertEqual(agentEnv["SSH_AUTH_SOCK"], socket)
        } else {
            XCTAssertNil(agentEnv["SSH_AUTH_SOCK"])
        }
        XCTAssertNil(agentEnv["SSH_ASKPASS"])
        XCTAssertNil(agentEnv["SSH_ASKPASS_REQUIRE"])
        XCTAssertEqual(agentEnv["TERM"], "xterm-test")

        let launch = try SystemSSHSupport.askpassLaunchEnvironment(passphrase: secret)
        addTeardownBlock { launch.cleanup() }
        let merged = SystemSSHSupport.makeLaunchEnvironment(config: config, plan: plan, askpassEnvironment: launch.env)
        XCTAssertEqual(merged["SSH_ASKPASS"], try XCTUnwrap(Bundle.main.executablePath))
        XCTAssertEqual(merged["SSH_ASKPASS_REQUIRE"], "force")
        XCTAssertNotNil(merged["MACXTERM_ASKPASS_SOCKET"])
        XCTAssertNil(merged["SSH_AUTH_SOCK"])
        XCTAssertFalse(merged.values.contains { $0.contains(secret) }, "环境变量值不得包含口令")
        XCTAssertFalse(merged.keys.contains { $0.hasPrefix("GIT_") })
        launch.cleanup()
    }

    // MARK: - Askpass 传输

    func testAskpassPipeReadAndSocketTransport() throws {
        // 纯函数：从 pipe fd 读取全部字节。
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0)
        addTeardownBlock {
            if fds[0] >= 0 { Darwin.close(fds[0]) }
            if fds[1] >= 0 { Darwin.close(fds[1]) }
        }
        let payload = Data("p@ss phrase with spaces".utf8)
        _ = payload.withUnsafeBytes { Darwin.write(fds[1], $0.baseAddress, payload.count) }
        Darwin.close(fds[1])
        fds[1] = -1
        XCTAssertEqual(SystemSSHSupport.readAskpass(fd: fds[0]), payload)
        XCTAssertEqual(SystemSSHSupport.readAskpass(fd: fds[0]), Data(), "EOF 后再次读取为空")
        Darwin.close(fds[0])
        fds[0] = -1

        // 实际传输：一次性 AF_UNIX socket（真实 OpenSSH 会关闭 fd>=3，不能依赖继承 fd）。
        let secret = "socket-passphrase-测试-42"
        let launch = try SystemSSHSupport.askpassLaunchEnvironment(passphrase: secret)
        addTeardownBlock { launch.cleanup() }
        let executable = try XCTUnwrap(Bundle.main.executablePath)
        XCTAssertEqual(launch.env["SSH_ASKPASS"], executable)
        XCTAssertEqual(launch.env["SSH_ASKPASS_REQUIRE"], "force")
        let socketPath = try XCTUnwrap(launch.env["MACXTERM_ASKPASS_SOCKET"])
        XCTAssertTrue(socketPath.hasPrefix("/tmp/mx-askpass-"))
        XCTAssertFalse(launch.env.values.contains { $0.contains(secret) }, "askpass 环境变量值不得包含口令")
        let directory = (socketPath as NSString).deletingLastPathComponent
        let directoryMode = ((try FileManager.default.attributesOfItem(atPath: directory))[.posixPermissions] as? NSNumber)?.intValue
        let socketMode = ((try FileManager.default.attributesOfItem(atPath: socketPath))[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(directoryMode, 0o700)
        XCTAssertEqual(socketMode, 0o600)
        XCTAssertEqual(SystemSSHSupport.readAskpass(socketPath: socketPath), Data(secret.utf8))
        XCTAssertEqual(SystemSSHSupport.readAskpass(socketPath: socketPath), Data(), "socket 一次性，发送后即关闭并删除")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory))
        launch.cleanup()
        launch.cleanup()

        // 未被 ssh 使用时的 cleanup 也必须删除 socket 目录。
        let unused = try SystemSSHSupport.askpassLaunchEnvironment(passphrase: "unused-secret")
        let unusedSocket = try XCTUnwrap(unused.env["MACXTERM_ASKPASS_SOCKET"])
        let unusedDirectory = (unusedSocket as NSString).deletingLastPathComponent
        XCTAssertTrue(FileManager.default.fileExists(atPath: unusedDirectory))
        unused.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: unusedDirectory))

        let empty = try SystemSSHSupport.askpassLaunchEnvironment(passphrase: "")
        XCTAssertTrue(empty.env.isEmpty)
        XCTAssertEqual(empty.env["SSH_ASKPASS"], nil)
        empty.cleanup()
    }

    // MARK: - 解析与错误映射

    func testHostKeyParsingAndExitMapping() throws {
        let ed25519 = try generateKey(name: "parse_ed25519", type: "ed25519")
        let rsa = try generateKey(name: "parse_rsa", type: "rsa", bits: 2048)
        let edLine = try makeHostKeyLine(privateKeyURL: ed25519)
        let rsaLine = try makeHostKeyLine(privateKeyURL: rsa)
        let scan = """
        # banner comment
        [example.com]:2222 ssh-ed25519 \(edLine.base64)
        [example.com]:2222 ssh-ed25519 \(edLine.base64)
        [example.com]:2222 ssh-rsa \(rsaLine.base64)
        malformed
        bad ssh-ed25519 not-base64!!
        bad ssh-rsa \(edLine.base64)
        bad ssh-dss \(edLine.base64)
        """
        let parsed = SystemSSHSupport.parseHostKeyLines(scan)
        XCTAssertEqual(parsed.map(\.keyType), ["ssh-ed25519", "ssh-rsa"], "去重、校验 blob 算法并按偏好排序")
        XCTAssertEqual(parsed[0].fingerprint, edLine.fingerprint)
        XCTAssertEqual(parsed[0].fingerprint, HostKeyFingerprint.fingerprint(blob: try XCTUnwrap(Data(base64Encoded: edLine.base64))))
        XCTAssertEqual(parsed[1].fingerprint, rsaLine.fingerprint)
        XCTAssertTrue(parsed[0].fingerprint.hasPrefix("SHA256:"))

        XCTAssertNil(SystemSSHSupport.mapSSHExit(exitStatus: 0, diagnostics: "anything"))
        XCTAssertNil(SystemSSHSupport.mapSSHExit(exitStatus: 7, diagnostics: "remote command exit"), "非 255 是远端命令退出码")
        XCTAssertNil(SystemSSHSupport.mapSSHExit(exitStatus: 1, diagnostics: "Permission denied"), "非 255 不映射为连接错误")
        if case .authenticationFailed = SystemSSHSupport.mapSSHExit(exitStatus: 255, diagnostics: "Permission denied (publickey).") {} else {
            XCTFail("Permission denied 应映射为 authenticationFailed")
        }
        if case .authenticationFailed = SystemSSHSupport.mapSSHExit(exitStatus: 255, diagnostics: "Load key: incorrect passphrase supplied to decrypt private key") {} else {
            XCTFail("passphrase 错误应映射为 authenticationFailed")
        }
        if case .authenticationFailed = SystemSSHSupport.mapSSHExit(exitStatus: 255, diagnostics: "Could not open a connection to your authentication agent.") {} else {
            XCTFail("agent 不可用应映射为 authenticationFailed")
        }
        XCTAssertEqual(SystemSSHSupport.mapSSHExit(exitStatus: 255, diagnostics: "Host key verification failed."), .hostKeyRejected)
        XCTAssertEqual(SystemSSHSupport.mapSSHExit(exitStatus: 255, diagnostics: "WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!"), .hostKeyRejected)
        if case .connectFailed = SystemSSHSupport.mapSSHExit(exitStatus: 255, diagnostics: "ssh: connect to host example.com port 22: Connection timed out") {} else {
            XCTFail("连接超时应映射为 connectFailed")
        }
        if case .connectFailed = SystemSSHSupport.mapSSHExit(exitStatus: 255, diagnostics: "ssh: Could not resolve hostname example.invalid: nodename nor servname provided") {} else {
            XCTFail("无法解析主机名应映射为 connectFailed")
        }
        if case .channelFailed = SystemSSHSupport.mapSSHExit(exitStatus: nil, diagnostics: "") {} else {
            XCTFail("被信号终止应映射为 channelFailed")
        }
    }

    func testFetchHostKeysRejectsIncompleteConfigWithoutNetwork() async {
        let config = SSHConfig(host: "", port: 22, user: "alice")
        do {
            _ = try await SystemSSHSupport.fetchHostKeys(config: config)
            XCTFail("不完整配置应直接失败")
        } catch SSHError.invalidConfig {
            // 预期：在启动 ssh-keyscan 之前校验失败，不访问网络。
        } catch {
            XCTFail("应抛 invalidConfig，实际: \(error)")
        }
    }

    func testMakeHostKeyConfirmationGroupsJumpsBeforeFinalTarget() throws {
        let text = """
        Host jump1
            HostName 10.0.0.1
            Port 2201
        Host jump2
            HostName 10.0.0.2
            Port 2202
        Host final.test
            HostName 10.0.0.3
            Port 2203
            User app
            ProxyJump jump1, jump2
        """
        let resolved = try SSHConfigWhitelist.resolve(host: "final.test", user: "fallback", port: 22, configText: text)
        let b64 = "AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        let fp = "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        let key = HostKeyLine(keyType: "ssh-ed25519", base64: b64, blob: Data(base64Encoded: b64)!, fingerprint: fp)
        let entries = resolved.knownHostsTargets.map { ($0.host, $0.port, [key]) }
        let cfg = SSHConfig(host: "final.test", port: 22, user: "fallback", authMethod: .custom)
        let confirmation = SystemSSHSupport.makeHostKeyConfirmation(config: cfg, resolved: resolved, entries: entries)

        XCTAssertEqual(confirmation.hops.count, 3)
        XCTAssertEqual(confirmation.jumpHops.map(\.alias), ["jump1", "jump2"])
        XCTAssertEqual(confirmation.jumpHops.map(\.order), [1, 2])
        XCTAssertEqual(confirmation.jumpHops.map(\.role), [.jump, .jump])
        XCTAssertEqual(confirmation.finalHop?.host, "10.0.0.3")
        XCTAssertEqual(confirmation.finalHop?.port, 2203)
        XCTAssertEqual(confirmation.finalHop?.role, .finalTarget)
        XCTAssertEqual(confirmation.finalHop?.alias, "final.test")
        XCTAssertEqual(confirmation.finalHop?.knownHostsPattern, "[10.0.0.3]:2203")
        XCTAssertTrue(confirmation.jumpHops[0].title.contains("跳板机 #1（jump1）"))
        XCTAssertTrue(confirmation.finalHop?.title.contains("最终目标（final.test）") ?? false)
        let display = confirmation.displayText
        XCTAssertTrue(display.contains("跳板机（2 跳）:"))
        XCTAssertTrue(display.contains("最终目标:"))
        let jump1 = try XCTUnwrap(display.range(of: "跳板机 #1（jump1）")?.lowerBound)
        let jump2 = try XCTUnwrap(display.range(of: "跳板机 #2（jump2）")?.lowerBound)
        let final = try XCTUnwrap(display.range(of: "最终目标（final.test）")?.lowerBound)
        XCTAssertLessThan(jump1, jump2)
        XCTAssertLessThan(jump2, final)
        XCTAssertEqual(confirmation.flatText,
                       "10.0.0.3:2203 ssh-ed25519 \(fp)\n10.0.0.1:2201 ssh-ed25519 \(fp)\n10.0.0.2:2202 ssh-ed25519 \(fp)")
    }
}
