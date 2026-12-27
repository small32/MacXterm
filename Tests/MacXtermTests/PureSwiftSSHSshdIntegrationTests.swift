import XCTest
import Foundation
import Darwin
@testable import MacXterm

/// 纯 Swift NIOSSH 认证端到端联调：隔离的本机 sshd 只监听 127.0.0.1 的临时高端口，
/// 主机/客户端密钥、authorized_keys、ssh-agent socket 全部在临时目录或 /tmp 独立文件，
/// 不读取或修改用户 ~/.ssh、known_hosts、authorized_keys 与系统信任。
/// 设置 MACXTERM_TEST_PURESWIFT_SSHD=1 后运行：
/// `MACXTERM_TEST_PURESWIFT_SSHD=1 swift test --filter PureSwiftSSHSshdIntegrationTests`
final class PureSwiftSSHSshdIntegrationTests: XCTestCase {
    private enum Failure: Error { case keygen(String), sshdExited, timeout }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ chunk: Data) {
            lock.lock()
            data.append(chunk)
            lock.unlock()
        }

        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private final class Fixture {
        let root: URL
        let port: UInt16
        let server: Process
        let hostFingerprint: String
        let rsaKey: String
        let ed25519Key: String
        let encryptedEd25519Key: String
        let encryptedECDSAKey: String
        let encryptedRSAKey: String
        let passphrase = "macxterm-pureswift-passphrase"

        init() throws {
            let fm = FileManager.default
            let localRoot = fm.temporaryDirectory.appendingPathComponent("MacXtermPureSwiftSSH-" + UUID().uuidString)
            try fm.createDirectory(at: localRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            func path(_ name: String) -> String { localRoot.appendingPathComponent(name).path }
            func generate(_ name: String, type: String, bits: Int? = nil, passphrase: String = "") throws {
                var args = ["-q", "-t", type]
                if let bits { args += ["-b", String(bits)] }
                args += ["-N", passphrase, "-f", path(name), "-C", "sshd@macxterm"]
                let generator = Process()
                generator.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
                generator.arguments = args
                var environment = ProcessInfo.processInfo.environment
                environment["HOME"] = localRoot.path
                generator.environment = environment
                generator.standardInput = FileHandle.nullDevice
                generator.standardOutput = FileHandle.nullDevice
                generator.standardError = FileHandle.nullDevice
                try generator.run()
                generator.waitUntilExit()
                guard generator.terminationStatus == 0 else { throw Failure.keygen(name) }
            }
            let passphraseValue = "macxterm-pureswift-passphrase"
            try generate("host", type: "ed25519")
            try generate("id_ed25519", type: "ed25519")
            try generate("id_rsa", type: "rsa", bits: 2048)
            try generate("id_ed25519_enc", type: "ed25519", passphrase: passphraseValue)
            try generate("id_ecdsa_enc", type: "ecdsa", bits: 256, passphrase: passphraseValue)
            try generate("id_rsa_enc", type: "rsa", bits: 2048, passphrase: passphraseValue)
            var authorized = ""
            for name in ["id_ed25519", "id_rsa", "id_ed25519_enc", "id_ecdsa_enc", "id_rsa_enc"] {
                authorized += try String(contentsOfFile: path(name + ".pub"), encoding: .utf8)
            }
            try authorized.write(toFile: path("authorized_keys"), atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path("authorized_keys"))
            let sshPort = try Self.unusedPort()
            let settings = """
            ListenAddress 127.0.0.1
            Port \(sshPort)
            HostKey "\(path("host"))"
            AuthorizedKeysFile "\(path("authorized_keys"))"
            PidFile "\(path("sshd.pid"))"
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
            Subsystem sftp /usr/libexec/sftp-server
            """
            try settings.write(toFile: path("sshd_config"), atomically: true, encoding: .utf8)
            let sshd = Process()
            sshd.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
            sshd.arguments = ["-D", "-e", "-f", path("sshd_config")]
            sshd.standardOutput = FileHandle.nullDevice
            sshd.standardError = FileHandle.nullDevice
            try sshd.run()
            let deadline = Date().addingTimeInterval(6)
            while !fm.fileExists(atPath: path("sshd.pid")) {
                guard sshd.isRunning else {
                    sshd.terminate()
                    try? fm.removeItem(at: localRoot)
                    throw Failure.sshdExited
                }
                guard Date() < deadline else {
                    sshd.terminate()
                    try? fm.removeItem(at: localRoot)
                    throw Failure.timeout
                }
                usleep(20_000)
            }
            let pub = try String(contentsOfFile: path("host.pub"), encoding: .utf8)
            guard let token = pub.split(separator: " ").dropFirst().first, let blob = Data(base64Encoded: String(token)) else {
                sshd.terminate()
                try? fm.removeItem(at: localRoot)
                throw Failure.keygen("host.pub")
            }
            root = localRoot
            port = sshPort
            server = sshd
            hostFingerprint = HostKeyFingerprint.fingerprint(blob: blob)
            rsaKey = path("id_rsa")
            ed25519Key = path("id_ed25519")
            encryptedEd25519Key = path("id_ed25519_enc")
            encryptedECDSAKey = path("id_ecdsa_enc")
            encryptedRSAKey = path("id_rsa_enc")
        }

        func stop() {
            // Foundation 的 waitUntilExit 在部分退出路径不返回；用信号轮询并在超时后强制回收夹具。
            if server.isRunning { server.terminate() }
            let deadline = Date().addingTimeInterval(2)
            while kill(server.processIdentifier, 0) == 0 && Date() < deadline { usleep(20_000) }
            if kill(server.processIdentifier, 0) == 0 { kill(server.processIdentifier, SIGKILL) }
            try? FileManager.default.removeItem(at: root)
        }

        private static func unusedPort() throws -> UInt16 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure.timeout }
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let ok = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
                }
            }
            guard ok else { throw Failure.timeout }
            return UInt16(bigEndian: addr.sin_port)
        }
    }

    private func enabled() throws -> Fixture {
        guard ProcessInfo.processInfo.environment["MACXTERM_TEST_PURESWIFT_SSHD"] == "1" else {
            throw XCTSkip("设置 MACXTERM_TEST_PURESWIFT_SSHD=1 运行纯 Swift NIOSSH 的隔离 sshd/ssh-agent 联调")
        }
        let fm = FileManager.default
        for binary in ["/usr/sbin/sshd", "/usr/bin/ssh-keygen", "/usr/bin/ssh-agent", "/usr/bin/ssh-add", "/usr/libexec/sftp-server"] {
            guard fm.isExecutableFile(atPath: binary) else { throw XCTSkip("缺少 \(binary)") }
        }
        return try Fixture()
    }

    /// 连接、完成公钥认证，再启动交互 shell 执行 `echo <marker>; exit 7` 并核对退出码与输出。
    private func verifyShell(fixture: Fixture, authMethod: SSHAuthMethod, marker: String, label: String,
                             file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let config = SSHConfig(host: "127.0.0.1", port: fixture.port, user: NSUserName(),
                                   authMethod: authMethod, timeout: 10)
            let connection = try SSHConnection(config: config)
            defer { connection.close() }
            try connection.connect(hostKeyPolicy: .pinned(fingerprints: [fixture.hostFingerprint]))
            XCTAssertTrue(connection.isHandshakeComplete && connection.isActive, "\(label): 纯 Swift 认证未完成", file: file, line: line)
            let session = SSHSession(connection: connection)
            let output = OutputBox()
            session.onOutput = { output.append($0) }
            session.onExit = { _ in }
            try session.start(cols: 100, rows: 30)
            session.write("echo \(marker); exit 7\n")
            // 让出主 actor/主线程，使 SSHSession 派发到主队列的输出与退出回调能够执行。
            let deadline = Date().addingTimeInterval(15)
            while session.exitStatus == nil && Date() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertEqual(session.exitStatus, 7, "\(label): shell 退出码异常，输出尾部: \(output.text.suffix(300))", file: file, line: line)
            XCTAssertTrue(output.text.contains(marker), "\(label): 输出缺少标记 \(marker)，尾部: \(output.text.suffix(300))", file: file, line: line)
            session.close()
        } catch {
            XCTFail("\(label): 连接/会话失败: \(error)", file: file, line: line)
        }
    }

    func testPureSwiftPrivateKeyAuthenticationEndToEnd() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let cases: [(key: String, passphrase: String?, marker: String, label: String)] = [
            (fixture.rsaKey, nil, "MX_PURE_RSA_OK", "明文 RSA 自定义签名器"),
            (fixture.ed25519Key, nil, "MX_PURE_ED25519_OK", "明文 Ed25519 回归"),
            (fixture.encryptedEd25519Key, fixture.passphrase, "MX_PURE_ENC_ED25519_OK", "bcrypt Ed25519"),
            (fixture.encryptedECDSAKey, fixture.passphrase, "MX_PURE_ENC_ECDSA_OK", "bcrypt ECDSA"),
            (fixture.encryptedRSAKey, fixture.passphrase, "MX_PURE_ENC_RSA_OK", "bcrypt RSA"),
        ]
        for item in cases {
            let method = SSHAuthMethod.privateKey(path: item.key, passphrase: item.passphrase)
            XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: method), "\(item.label) 不应再回退系统 ssh")
            await verifyShell(fixture: fixture, authMethod: method, marker: item.marker, label: item.label)
        }
    }

    func testPureSwiftSSHAgentAuthenticationEndToEnd() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let fm = FileManager.default
        let cases: [(key: String, marker: String, label: String)] = [
            (fixture.rsaKey, "MX_PURE_AGENT_RSA_OK", "ssh-agent RSA（rsa-sha2-512 标志）"),
            (fixture.ed25519Key, "MX_PURE_AGENT_ED25519_OK", "ssh-agent Ed25519"),
        ]
        for item in cases {
            let socket = "/tmp/mx-pure-agent-" + String(UUID().uuidString.prefix(8)) + ".sock"
            let agent = Process()
            agent.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
            agent.arguments = ["-D", "-a", socket]
            agent.standardOutput = FileHandle.nullDevice
            agent.standardError = FileHandle.nullDevice
            try agent.run()
            func stopAgent() {
                // ssh-agent -D 收到 SIGTERM 后 Foundation 的 waitUntilExit 在部分环境不返回，改用信号轮询回收。
                if agent.isRunning { agent.terminate() }
                let stopDeadline = Date().addingTimeInterval(2)
                while kill(agent.processIdentifier, 0) == 0 && Date() < stopDeadline { usleep(20_000) }
                if kill(agent.processIdentifier, 0) == 0 { kill(agent.processIdentifier, SIGKILL) }
                try? fm.removeItem(atPath: socket)
            }
            let original = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
            defer {
                if let original { setenv("SSH_AUTH_SOCK", original, 1) } else { unsetenv("SSH_AUTH_SOCK") }
                stopAgent()
            }
            let deadline = Date().addingTimeInterval(5)
            while !fm.fileExists(atPath: socket) && Date() < deadline { usleep(20_000) }
            guard fm.fileExists(atPath: socket) else {
                XCTFail("\(item.label): 隔离 ssh-agent 未就绪")
                continue
            }
            let add = Process()
            add.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
            add.arguments = [item.key]
            var addEnvironment = ProcessInfo.processInfo.environment
            addEnvironment["SSH_AUTH_SOCK"] = socket
            addEnvironment["HOME"] = fixture.root.path
            add.environment = addEnvironment
            add.standardInput = FileHandle.nullDevice
            let addOutput = Pipe()
            add.standardOutput = addOutput
            add.standardError = addOutput
            try add.run()
            add.waitUntilExit()
            let message = String(decoding: addOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard add.terminationStatus == 0 else {
                XCTFail("\(item.label): ssh-add 失败（状态码 \(add.terminationStatus)）: \(message)")
                continue
            }
            setenv("SSH_AUTH_SOCK", socket, 1)
            await verifyShell(fixture: fixture, authMethod: .sshAgent, marker: item.marker, label: item.label)
        }
    }

    /// SftpClient 未改动：验证其 makeAuthMethod 经 OpenSSHKey.parse 与 SystemSSHSupport 判定后，
    /// RSA、bcrypt 加密私钥与 ssh-agent 均实际走纯 Swift NIOSSH 传输并完成上传/下载。
    func testPureSwiftSFTPAuthenticationEndToEnd() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let fm = FileManager.default
        let sftpRoot = fixture.root.appendingPathComponent("sftp")
        try fm.createDirectory(at: sftpRoot, withIntermediateDirectories: false)
        let localRoot = fixture.root.appendingPathComponent("local")
        try fm.createDirectory(at: localRoot, withIntermediateDirectories: true)
        func roundTrip(_ tag: String, keyPath: String?, passphrase: String?, useAgent: Bool = false) async throws {
            let config = SftpConfig(host: "127.0.0.1", port: fixture.port, user: NSUserName(),
                                    privateKeyPath: keyPath, privateKeyPassphrase: passphrase,
                                    connectTimeout: 8, idleTimeout: 15, retryCount: 0, useSSHAgent: useAgent)
            let client = RemoteSftpClient(config: config)
            client.hostKeyPolicy = .pinned(fingerprints: [fixture.hostFingerprint])
            try await client.connect()
            XCTAssertTrue(client.isConnected, "SFTP \(tag): 纯 Swift 认证应连接成功")
            let dir = sftpRoot.path + "/" + tag
            try await client.createDirectory(dir)
            let payload = Data((0..<50_000).map { UInt8(($0 * 13 + 7) & 0xff) })
            let source = localRoot.appendingPathComponent("source-\(tag).bin")
            try payload.write(to: source)
            try await client.upload(local: source, remote: dir + "/data.bin", progress: nil)
            XCTAssertEqual(try Data(contentsOf: sftpRoot.appendingPathComponent(tag + "/data.bin")), payload, "SFTP \(tag): 上传内容应一致")
            let target = localRoot.appendingPathComponent("target-\(tag).bin")
            try await client.download(remote: dir + "/data.bin", local: target, progress: nil)
            XCTAssertEqual(try Data(contentsOf: target), payload, "SFTP \(tag): 下载内容应一致")
            client.disconnect()
            XCTAssertFalse(client.isConnected)
        }
        let rsaMethod = SSHAuthMethod.privateKey(path: fixture.rsaKey, passphrase: nil)
        let encryptedEdMethod = SSHAuthMethod.privateKey(path: fixture.encryptedEd25519Key, passphrase: fixture.passphrase)
        let encryptedRSAMethod = SSHAuthMethod.privateKey(path: fixture.encryptedRSAKey, passphrase: fixture.passphrase)
        for method in [rsaMethod, encryptedEdMethod, encryptedRSAMethod, .sshAgent] {
            XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: method), "SFTP 认证不应再回退系统 ssh: \(method)")
        }
        try await roundTrip("rsa", keyPath: fixture.rsaKey, passphrase: nil)
        try await roundTrip("encrypted-ed25519", keyPath: fixture.encryptedEd25519Key, passphrase: fixture.passphrase)
        try await roundTrip("encrypted-rsa", keyPath: fixture.encryptedRSAKey, passphrase: fixture.passphrase)

        let socket = "/tmp/mx-pure-sftp-agent-" + String(UUID().uuidString.prefix(8)) + ".sock"
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        agent.arguments = ["-D", "-a", socket]
        agent.standardOutput = FileHandle.nullDevice
        agent.standardError = FileHandle.nullDevice
        try agent.run()
        func stopAgent() {
            if agent.isRunning { agent.terminate() }
            let stopDeadline = Date().addingTimeInterval(2)
            while kill(agent.processIdentifier, 0) == 0 && Date() < stopDeadline { usleep(20_000) }
            if kill(agent.processIdentifier, 0) == 0 { kill(agent.processIdentifier, SIGKILL) }
            try? fm.removeItem(atPath: socket)
        }
        let original = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        defer {
            if let original { setenv("SSH_AUTH_SOCK", original, 1) } else { unsetenv("SSH_AUTH_SOCK") }
            stopAgent()
        }
        let deadline = Date().addingTimeInterval(5)
        while !fm.fileExists(atPath: socket) && Date() < deadline { usleep(20_000) }
        guard fm.fileExists(atPath: socket) else {
            XCTFail("隔离 ssh-agent 未就绪")
            return
        }
        let add = Process()
        add.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
        add.arguments = [fixture.rsaKey]
        var addEnvironment = ProcessInfo.processInfo.environment
        addEnvironment["SSH_AUTH_SOCK"] = socket
        addEnvironment["HOME"] = fixture.root.path
        add.environment = addEnvironment
        add.standardInput = FileHandle.nullDevice
        let addOutput = Pipe()
        add.standardOutput = addOutput
        add.standardError = addOutput
        try add.run()
        add.waitUntilExit()
        let message = String(decoding: addOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard add.terminationStatus == 0 else {
            XCTFail("ssh-add 失败（状态码 \(add.terminationStatus)）: \(message)")
            return
        }
        setenv("SSH_AUTH_SOCK", socket, 1)
        try await roundTrip("agent-rsa", keyPath: nil, passphrase: nil, useAgent: true)
    }
}
