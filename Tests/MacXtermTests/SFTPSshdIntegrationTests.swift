import Darwin
import Foundation
import XCTest
@testable import MacXterm

/// 隔离的本机 sshd + sftp-server 联调：只监听 127.0.0.1 的临时高端口，密钥与文件都在临时目录，
/// 不读取或修改用户 ~/.ssh、known_hosts、authorized_keys。
final class SFTPSshdIntegrationTests: XCTestCase {
    private enum Failure: Error { case keygen, sftpServerMissing, sshdExited, timeout }

    private final class Fixture {
        let root: URL
        let port: UInt16
        let server: Process
        let hostFingerprint: String
        let hostRSAFingerprint: String
        let clientKey: String
        let rsaKey: String
        let encryptedKey: String
        /// bcrypt + chacha20-poly1305@openssh.com：纯 Swift 仅支持 AES CTR/CBC，此密钥继续覆盖系统 ssh 回退与 askpass。
        let legacyKey: String
        let passphrase = "macxterm-test-passphrase"
        var sftpRoot: String { root.appendingPathComponent("sftp").path }

        init() throws {
            let fm = FileManager.default
            guard fm.isExecutableFile(atPath: "/usr/libexec/sftp-server"),
                  fm.isExecutableFile(atPath: "/usr/sbin/sshd"),
                  fm.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else { throw Failure.sftpServerMissing }
            let rootURL = fm.temporaryDirectory.appendingPathComponent("MacXtermSFTP-" + UUID().uuidString)
            try fm.createDirectory(at: rootURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(atPath: rootURL.appendingPathComponent("sftp").path, withIntermediateDirectories: false)
            func path(_ name: String) -> String { rootURL.appendingPathComponent(name).path }
            let passphraseValue = "macxterm-test-passphrase"
            for key in ["host", "host-rsa", "client", "rsa", "encrypted", "legacy"] {
                let generator = Process()
                generator.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
                var args = ["-q", "-N", (key == "encrypted" || key == "legacy") ? passphraseValue : "", "-f", path(key)]
                args += (key == "rsa" || key == "host-rsa") ? ["-t", "rsa", "-b", "2048"] : ["-t", "ed25519"]
                if key == "legacy" { args += ["-Z", "chacha20-poly1305@openssh.com"] }
                generator.arguments = args
                try generator.run()
                generator.waitUntilExit()
                guard generator.terminationStatus == 0 else { throw Failure.keygen }
            }
            var authorized = ""
            for key in ["client", "rsa", "encrypted", "legacy"] {
                authorized += try String(contentsOfFile: path(key + ".pub"), encoding: .utf8)
            }
            try authorized.write(toFile: path("authorized_keys"), atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path("authorized_keys"))
            let sshPort = try Self.unusedPort()
            let settings = """
            ListenAddress 127.0.0.1
            Port \(sshPort)
            HostKey "\(path("host"))"
            HostKey "\(path("host-rsa"))"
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
            sshd.standardError = FileHandle.nullDevice
            sshd.standardOutput = FileHandle.nullDevice
            try sshd.run()
            let deadline = Date().addingTimeInterval(6)
            while !fm.fileExists(atPath: path("sshd.pid")) {
                guard sshd.isRunning else { throw Failure.sshdExited }
                guard Date() < deadline else { throw Failure.timeout }
                usleep(20_000)
            }
            let pub = try String(contentsOfFile: path("host.pub"), encoding: .utf8)
            guard let token = pub.split(separator: " ").dropFirst().first, let blob = Data(base64Encoded: String(token)) else {
                sshd.terminate()
                sshd.waitUntilExit()
                throw Failure.keygen
            }
            let rsaPub = try String(contentsOfFile: path("host-rsa.pub"), encoding: .utf8)
            guard let rsaToken = rsaPub.split(separator: " ").dropFirst().first,
                  let rsaBlob = Data(base64Encoded: String(rsaToken)) else {
                sshd.terminate()
                throw Failure.keygen
            }
            root = rootURL
            port = sshPort
            server = sshd
            hostFingerprint = HostKeyFingerprint.fingerprint(blob: blob)
            hostRSAFingerprint = HostKeyFingerprint.fingerprint(blob: rsaBlob)
            clientKey = path("client")
            rsaKey = path("rsa")
            encryptedKey = path("encrypted")
            legacyKey = path("legacy")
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
        guard ProcessInfo.processInfo.environment["MACXTERM_TEST_SFTP_SSHD"] == "1" else {
            throw XCTSkip("设置 MACXTERM_TEST_SFTP_SSHD=1 运行隔离 sshd 的 SFTP 联调")
        }
        return try Fixture()
    }

    private func client(_ fixture: Fixture, key: String, passphrase: String? = nil) -> RemoteSftpClient {
        let client = RemoteSftpClient(config: SftpConfig(host: "127.0.0.1", port: fixture.port, user: NSUserName(),
                                                         privateKeyPath: key, privateKeyPassphrase: passphrase,
                                                         connectTimeout: 8, idleTimeout: 15, retryCount: 0))
        client.hostKeyPolicy = .pinned(fingerprints: [fixture.hostFingerprint])
        return client
    }

    private func isCancelled(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let e = error as? SftpError, case .cancelled = e { return true }
        return false
    }

    private func payload(_ count: Int, seed: UInt8 = 1) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 31) &+ Int(seed)) })
    }

    func testSFTPEd25519PrivateKeyRoundTrip() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let client = client(fixture, key: fixture.clientKey)
        try await client.connect()
        XCTAssertTrue(client.isConnected)
        let dir = fixture.sftpRoot + "/roundtrip"
        try await client.createDirectory(dir)
        let local = fixture.root.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let source = local.appendingPathComponent("upload.bin")
        let data = payload(100_000)
        try data.write(to: source)
        let remote = dir + "/data.bin"
        try await client.upload(local: source, remote: remote, progress: nil)
        let remoteLocal = fixture.root.appendingPathComponent("sftp/roundtrip/data.bin")
        XCTAssertEqual(try Data(contentsOf: remoteLocal), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteLocal.path + ".macxterm-part"))
        let target = local.appendingPathComponent("download.bin")
        try await client.download(remote: remote, local: target, progress: nil)
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path + ".macxterm-part"))
        let renamed = dir + "/renamed.bin"
        try await client.rename(from: remote, to: renamed)
        let listing = try await client.listDirectory(dir)
        XCTAssertTrue(listing.contains { $0.name == "renamed.bin" })
        try await client.remove(renamed)
        client.disconnect()
        XCTAssertFalse(client.isConnected)
    }

    func testSFTPResumeCleanupAndAtomicOverwrite() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let client = client(fixture, key: fixture.clientKey)
        try await client.connect()
        let fm = FileManager.default
        let dir = fixture.sftpRoot + "/resume"
        try await client.createDirectory(dir)
        let local = fixture.root.appendingPathComponent("local-resume")
        try fm.createDirectory(at: local, withIntermediateDirectories: true)
        let remoteDirLocal = fixture.root.appendingPathComponent("sftp/resume")

        // 覆盖已有目标：先上传 data1，再用 data2 上传同一目标。
        let data1 = payload(80_000, seed: 1)
        let data2 = payload(80_000, seed: 7)
        let file1 = local.appendingPathComponent("one.bin")
        let file2 = local.appendingPathComponent("two.bin")
        try data1.write(to: file1)
        try data2.write(to: file2)
        let overwrite = dir + "/overwrite.bin"
        try await client.upload(local: file1, remote: overwrite, progress: nil)
        try await client.upload(local: file2, remote: overwrite, progress: nil)
        XCTAssertEqual(try Data(contentsOf: remoteDirLocal.appendingPathComponent("overwrite.bin")), data2)

        // 下载续传：已有 .macxterm-part 时从偏移继续。
        let big = payload(300_000, seed: 3)
        let remoteBigLocal = remoteDirLocal.appendingPathComponent("big.bin")
        try big.write(to: remoteBigLocal)
        let resumeTarget = local.appendingPathComponent("big-download.bin")
        try big.prefix(65_536).write(to: URL(fileURLWithPath: resumeTarget.path + ".macxterm-part"))
        client.partialPolicy = .keepForResume
        var firstProgress: Int64?
        try await client.download(remote: dir + "/big.bin", local: resumeTarget, progress: { done, _ in
            if firstProgress == nil { firstProgress = done }
        })
        XCTAssertEqual(firstProgress, 65_536)
        XCTAssertEqual(try Data(contentsOf: resumeTarget), big)
        XCTAssertFalse(fm.fileExists(atPath: resumeTarget.path + ".macxterm-part"))

        // 下载失败清理：取消后不留下临时文件。
        client.partialPolicy = .cleanup
        client.resetCancellation()
        let cancelledTarget = local.appendingPathComponent("cancelled.bin")
        var requestedCancel = false
        do {
            try await client.download(remote: dir + "/big.bin", local: cancelledTarget, progress: { done, _ in
                if done >= 32_768, !requestedCancel { requestedCancel = true; client.cancel() }
            })
            XCTFail("取消后不应成功")
        } catch {
            XCTAssertTrue(isCancelled(error), "应报告取消: \(error)")
        }
        XCTAssertFalse(fm.fileExists(atPath: cancelledTarget.path))
        XCTAssertFalse(fm.fileExists(atPath: cancelledTarget.path + ".macxterm-part"))

        // 上传失败清理：远端临时文件被删除，目标保持不存在。
        client.resetCancellation()
        let cleanSource = local.appendingPathComponent("clean-source.bin")
        let cleanData = payload(300_000, seed: 9)
        try cleanData.write(to: cleanSource)
        let cleanRemote = dir + "/up-clean.bin"
        var cancelledUpload = false
        do {
            try await client.upload(local: cleanSource, remote: cleanRemote, progress: { done, _ in
                if done >= 32_768, !cancelledUpload { cancelledUpload = true; client.cancel() }
            })
            XCTFail("取消后不应成功")
        } catch {
            XCTAssertTrue(isCancelled(error), "应报告取消: \(error)")
        }
        XCTAssertFalse(fm.fileExists(atPath: remoteDirLocal.appendingPathComponent("up-clean.bin").path))
        XCTAssertFalse(fm.fileExists(atPath: remoteDirLocal.appendingPathComponent("up-clean.bin.macxterm-part").path))

        // 上传续传：保留临时文件后再次上传，从已发送偏移继续。
        client.partialPolicy = .keepForResume
        client.resetCancellation()
        let resumeRemote = dir + "/up-resume.bin"
        let resumeSource = local.appendingPathComponent("resume-source.bin")
        let resumeData = payload(300_000, seed: 11)
        try resumeData.write(to: resumeSource)
        var stopped = false
        do {
            try await client.upload(local: resumeSource, remote: resumeRemote, progress: { done, _ in
                if done >= 65_536, !stopped { stopped = true; client.cancel() }
            })
            XCTFail("取消后不应成功")
        } catch {
            XCTAssertTrue(isCancelled(error))
        }
        let partLocal = remoteDirLocal.appendingPathComponent("up-resume.bin.macxterm-part")
        let keptSize = (try fm.attributesOfItem(atPath: partLocal.path)[.size] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(keptSize, 0)
        XCTAssertLessThan(keptSize, Int64(resumeData.count))
        client.resetCancellation()
        var firstUpload: Int64?
        try await client.upload(local: resumeSource, remote: resumeRemote, progress: { done, _ in
            if firstUpload == nil { firstUpload = done }
        })
        XCTAssertEqual(firstUpload, keptSize)
        XCTAssertEqual(try Data(contentsOf: remoteDirLocal.appendingPathComponent("up-resume.bin")), resumeData)
        XCTAssertFalse(fm.fileExists(atPath: partLocal.path))
        client.disconnect()
    }

    func testSFTPSymlinksAreSkippedAndNotFollowed() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let fm = FileManager.default
        let client = client(fixture, key: fixture.clientKey)
        try await client.connect()
        let remoteTree = fixture.root.appendingPathComponent("sftp/tree")
        let sub = remoteTree.appendingPathComponent("sub")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: remoteTree.appendingPathComponent("a.txt"))
        try Data("nested".utf8).write(to: sub.appendingPathComponent("b.txt"))
        let secret = fixture.root.appendingPathComponent("outside-secret.txt")
        try Data("outside".utf8).write(to: secret)
        try fm.createSymbolicLink(at: remoteTree.appendingPathComponent("link"), withDestinationURL: secret)
        try fm.createSymbolicLink(at: sub.appendingPathComponent("up"), withDestinationURL: remoteTree)

        let listing = try await client.listDirectory(remoteTree.path)
        XCTAssertTrue(listing.first { $0.name == "link" }?.isSymbolicLink == true)
        XCTAssertTrue(listing.first { $0.name == "a.txt" }?.isSymbolicLink == false)
        XCTAssertTrue(listing.first { $0.name == "sub" }?.isDirectory == true)

        let localTarget = fixture.root.appendingPathComponent("download-tree")
        let rootEntry = SftpEntry(path: remoteTree.path, name: "tree", isDirectory: true)
        let skipped = try await SftpRecursiveTransfer.download(rootEntry, client: client, into: localTarget, progress: nil)
        XCTAssertTrue(skipped.contains("link"))
        XCTAssertEqual(try Data(contentsOf: localTarget.appendingPathComponent("a.txt")), Data("hello".utf8))
        XCTAssertEqual(try Data(contentsOf: localTarget.appendingPathComponent("sub/b.txt")), Data("nested".utf8))
        XCTAssertFalse(fm.fileExists(atPath: localTarget.appendingPathComponent("link").path))
        XCTAssertFalse(fm.fileExists(atPath: localTarget.appendingPathComponent("sub/up").path))

        // 用户直接选中的符号链接应被拒绝，而不是跟随。
        let linkEntry = SftpEntry(path: remoteTree.appendingPathComponent("link").path, name: "link",
                                  isDirectory: false, isSymbolicLink: true)
        do {
            _ = try await SftpRecursiveTransfer.download(linkEntry, client: client,
                                                         into: fixture.root.appendingPathComponent("direct"), progress: nil)
            XCTFail("符号链接不应被下载")
        } catch {
            XCTAssertEqual(error as? MXSFTPPathError, .symlink("link"))
        }

        // 上传本地目录中的符号链接也被跳过。
        let localTree = fixture.root.appendingPathComponent("local-tree")
        try fm.createDirectory(at: localTree, withIntermediateDirectories: true)
        try Data("local".utf8).write(to: localTree.appendingPathComponent("file.txt"))
        try fm.createSymbolicLink(at: localTree.appendingPathComponent("escape"), withDestinationURL: secret)
        let remoteTarget = fixture.sftpRoot + "/uploaded-tree"
        try await client.createDirectory(remoteTarget)
        let uploadSkipped = try await SftpRecursiveTransfer.upload(localTree, client: client,
                                                                   into: remoteTarget, progress: nil)
        XCTAssertTrue(uploadSkipped.contains("escape"))
        let uploaded = fixture.root.appendingPathComponent("sftp/uploaded-tree/local-tree")
        XCTAssertEqual(try Data(contentsOf: uploaded.appendingPathComponent("file.txt")), Data("local".utf8))
        XCTAssertFalse(fm.fileExists(atPath: uploaded.appendingPathComponent("escape").path))
        client.disconnect()
    }

    // MARK: - 系统 ssh 回退：RSA / bcrypt / ssh-agent

    private func roundTrip(_ client: RemoteSftpClient, fixture: Fixture, tag: String) async throws {
        try await client.connect()
        XCTAssertTrue(client.isConnected)
        let dir = fixture.sftpRoot + "/fallback-" + tag
        try await client.createDirectory(dir)
        let local = fixture.root.appendingPathComponent("local-" + tag)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let source = local.appendingPathComponent("source.bin")
        let data = payload(70_000, seed: UInt8(tag.utf8.first ?? 1))
        try data.write(to: source)
        try await client.upload(local: source, remote: dir + "/data.bin", progress: nil)
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("sftp/fallback-\(tag)/data.bin")), data)
        let target = local.appendingPathComponent("target.bin")
        try await client.download(remote: dir + "/data.bin", local: target, progress: nil)
        XCTAssertEqual(try Data(contentsOf: target), data)
        client.disconnect()
        XCTAssertFalse(client.isConnected)
    }

    func testSFTPRSAPrivateKeyUsesPureSwift() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: fixture.rsaKey, passphrase: nil)))
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: fixture.clientKey, passphrase: nil)))
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.sshAgent))
        let client = client(fixture, key: fixture.rsaKey)
        var confirmed: [String] = []
        client.hostKeyConfirmation = { fingerprint in
            confirmed.append(fingerprint)
            return true
        }
        try await roundTrip(client, fixture: fixture, tag: "rsa")
        XCTAssertTrue(confirmed.isEmpty, "RSA 已走纯 Swift NIOSSH，不应触发系统回退的确认闭包")
    }

    func testSFTPRejectsUnconfirmedHostKeyBeforeAuthentication() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        // 系统 ssh 回退路径：legacy bcrypt（chacha20-poly1305@openssh.com）私钥，用户拒绝主机密钥指纹。
        let fallback = client(fixture, key: fixture.legacyKey, passphrase: fixture.passphrase)
        fallback.hostKeyConfirmation = { _ in false }
        do {
            try await fallback.connect()
            XCTFail("拒绝主机密钥后不应连接成功")
        } catch {
            guard case SftpError.hostKeyRejected = error else {
                XCTFail("应报告主机密钥被拒绝，实际：\(error)")
                return
            }
        }
        XCTAssertFalse(fallback.isConnected)
        // 纯 Swift NIOSSH 路径：hostKeyPolicy.custom 返回 false 时同样不得连接。
        let pure = client(fixture, key: fixture.rsaKey)
        pure.hostKeyPolicy = .custom { _ in false }
        pure.hostKeyConfirmation = nil
        do {
            try await pure.connect()
            XCTFail("NIOSSH 路径拒绝主机密钥后不应连接成功")
        } catch {
            XCTAssertFalse(pure.isConnected)
        }
    }

    func testSFTPBcryptEncryptedPrivateKeyUsesPureSwift() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let method = SSHAuthMethod.privateKey(path: fixture.encryptedKey, passphrase: fixture.passphrase)
        XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(method), "aes256-ctr 的 bcrypt 私钥已由纯 Swift 解密")
        let client = client(fixture, key: fixture.encryptedKey, passphrase: fixture.passphrase)
        try await roundTrip(client, fixture: fixture, tag: "bcrypt")
    }

    /// 纯 Swift 尚未实现的 bcrypt 加密算法（chacha20-poly1305@openssh.com）继续走系统 ssh 回退 + askpass socket。
    /// ssh-keygen -Z 可生成该 cipher；AES CTR/CBC 已由纯 Swift 支持，不再作为 legacy fixture。
    func testSFTPLegacyChaChaPolyBcryptCipherUsesSystemSSHAskpass() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let method = SSHAuthMethod.privateKey(path: fixture.legacyKey, passphrase: fixture.passphrase)
        XCTAssertTrue(SystemSSHSupport.requiresSystemSSH(method))
        let client = client(fixture, key: fixture.legacyKey, passphrase: fixture.passphrase)
        var confirmed: [String] = []
        client.hostKeyConfirmation = { fingerprint in
            confirmed.append(fingerprint)
            return true
        }
        try await roundTrip(client, fixture: fixture, tag: "legacy")
        XCTAssertEqual(confirmed, [fixture.hostFingerprint], "系统 ssh 回退必须先用确认过的首选指纹")
    }

    func testSFTPBcryptWrongPassphraseFailsWithoutConnecting() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let client = client(fixture, key: fixture.encryptedKey, passphrase: "definitely-wrong-passphrase")
        client.hostKeyConfirmation = { _ in true }
        do {
            try await client.connect()
            XCTFail("错误口令不应通过认证")
        } catch {
            // 纯 Swift 解密在发起认证前就应识别错误口令，不再回退系统 ssh。
            guard case SftpError.keyFailed = error else {
                XCTFail("应报告私钥口令错误，实际：\(error)")
                return
            }
            XCTAssertFalse(client.isConnected)
        }
    }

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

    /// 系统 ssh 终端回退：仅 legacy chacha20-poly1305@openssh.com 的 bcrypt 加密算法仍需回退；PTY 中运行交互 shell 并核对回显与退出码。
    func testSystemSSHSessionRunsShellWithLegacyChaChaPolyBcrypt() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let cases: [(String, String?, String)] = [
            (fixture.legacyKey, fixture.passphrase, "MX_LEGACY_BCRYPT_SHELL_OK")
        ]
        for (key, passphrase, marker) in cases {
            let config = SSHConfig(host: "127.0.0.1", port: fixture.port, user: NSUserName(),
                                   authMethod: .privateKey(path: key, passphrase: passphrase), timeout: 8)
            let keys = try await SystemSSHSupport.fetchHostKeys(config: config)
            XCTAssertFalse(keys.isEmpty)
            let session = try SystemSSHSession(config: config, hostKeys: keys)
            let output = OutputBox()
            session.onOutput = { output.append($0) }
            try session.start(cols: 100, rows: 30)
            session.write("echo \(marker); exit 7\n")
            let deadline = Date().addingTimeInterval(15)
            while session.exitStatus == nil && Date() < deadline { usleep(50_000) }
            XCTAssertEqual(session.exitStatus, 7, "输出: \(output.text.suffix(300))")
            XCTAssertTrue(output.text.contains(marker), "输出: \(output.text.suffix(300))")
            session.close()
        }
    }

    func testSFTPSSHAgentUsesIsolatedAgent() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let fm = FileManager.default
        let socket = "/tmp/mx-agent-" + String(UUID().uuidString.prefix(8)) + ".sock"
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        agent.arguments = ["-D", "-a", socket]
        agent.standardOutput = FileHandle.nullDevice
        agent.standardError = FileHandle.nullDevice
        try agent.run()
        defer {
            // ssh-agent -D 在部分环境收到 SIGTERM 后 Foundation 的 waitUntilExit 不返回，改用信号轮询回收。
            if agent.isRunning { agent.terminate() }
            let stopDeadline = Date().addingTimeInterval(2)
            while kill(agent.processIdentifier, 0) == 0 && Date() < stopDeadline { usleep(20_000) }
            if kill(agent.processIdentifier, 0) == 0 { kill(agent.processIdentifier, SIGKILL) }
            try? fm.removeItem(atPath: socket)
        }
        let deadline = Date().addingTimeInterval(5)
        while !fm.fileExists(atPath: socket) && Date() < deadline { usleep(20_000) }
        XCTAssertTrue(fm.fileExists(atPath: socket), "隔离 ssh-agent 未就绪")
        let add = Process()
        add.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
        add.arguments = [fixture.clientKey]
        var addEnvironment = ProcessInfo.processInfo.environment
        addEnvironment["SSH_AUTH_SOCK"] = socket
        add.environment = addEnvironment
        add.standardInput = FileHandle.nullDevice
        add.standardOutput = FileHandle.nullDevice
        add.standardError = FileHandle.nullDevice
        try add.run()
        add.waitUntilExit()
        XCTAssertEqual(add.terminationStatus, 0, "ssh-add 应成功加入临时密钥")
        let original = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        setenv("SSH_AUTH_SOCK", socket, 1)
        defer {
            if let original { setenv("SSH_AUTH_SOCK", original, 1) } else { unsetenv("SSH_AUTH_SOCK") }
        }
        let client = RemoteSftpClient(config: SftpConfig(host: "127.0.0.1", port: fixture.port, user: NSUserName(),
                                                         connectTimeout: 8, idleTimeout: 15, retryCount: 0,
                                                         useSSHAgent: true))
        client.hostKeyConfirmation = { _ in true }
        try await roundTrip(client, fixture: fixture, tag: "agent")
    }

    // MARK: - 复核回归：续传归属、旧临时文件与主机密钥选择

    func testSFTPUploadRewritesStaleLargerPartial() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let client = client(fixture, key: fixture.clientKey)
        try await client.connect()
        let fm = FileManager.default
        let dir = fixture.sftpRoot + "/stale"
        try await client.createDirectory(dir)
        let local = fixture.root.appendingPathComponent("local-stale")
        try fm.createDirectory(at: local, withIntermediateDirectories: true)
        let source = local.appendingPathComponent("fresh.bin")
        let fresh = payload(120_000, seed: 5)
        try fresh.write(to: source)
        let remoteLocal = fixture.root.appendingPathComponent("sftp/stale")
        let stalePart = remoteLocal.appendingPathComponent("target.bin.macxterm-part")
        try payload(200_000, seed: 99).write(to: stalePart)
        var first: Int64?
        try await client.upload(local: source, remote: dir + "/target.bin", progress: { done, _ in
            if first == nil { first = done }
        })
        XCTAssertEqual(first, 0, "旧临时文件大于本地文件时必须从头重写")
        XCTAssertEqual(try Data(contentsOf: remoteLocal.appendingPathComponent("target.bin")), fresh)
        XCTAssertFalse(fm.fileExists(atPath: stalePart.path))
        client.disconnect()
    }

    func testSFTPPartialPathsThatAreNotRegularFilesAreRejected() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        let client = client(fixture, key: fixture.clientKey)
        try await client.connect()
        let fm = FileManager.default
        let dir = fixture.sftpRoot + "/guards"
        try await client.createDirectory(dir)
        let remoteLocal = fixture.root.appendingPathComponent("sftp/guards")
        let local = fixture.root.appendingPathComponent("local-guards")
        try fm.createDirectory(at: local, withIntermediateDirectories: true)
        try payload(40_000, seed: 2).write(to: remoteLocal.appendingPathComponent("source.bin"))

        // 下载：本地 part 路径是目录 → 拒绝且不删除其中文件。
        let blockedTarget = local.appendingPathComponent("blocked.bin")
        let blockedPart = URL(fileURLWithPath: blockedTarget.path + ".macxterm-part")
        try fm.createDirectory(at: blockedPart, withIntermediateDirectories: true)
        let localMarker = blockedPart.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: localMarker)
        do {
            try await client.download(remote: dir + "/source.bin", local: blockedTarget, progress: nil)
            XCTFail("应拒绝目录形式的本地 part")
        } catch {
            XCTAssertFalse(fm.fileExists(atPath: blockedTarget.path))
        }
        XCTAssertTrue(fm.fileExists(atPath: localMarker.path))

        // 上传：远端 part 是目录 → 拒绝且保留。
        let blockedUp = remoteLocal.appendingPathComponent("blocked-up.bin.macxterm-part")
        try fm.createDirectory(at: blockedUp, withIntermediateDirectories: true)
        let remoteMarker = blockedUp.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: remoteMarker)
        let uploadSource = local.appendingPathComponent("up.bin")
        try payload(10_000, seed: 3).write(to: uploadSource)
        do {
            try await client.upload(local: uploadSource, remote: dir + "/blocked-up.bin", progress: nil)
            XCTFail("应拒绝目录形式的远端 part")
        } catch {
            XCTAssertFalse(fm.fileExists(atPath: remoteLocal.appendingPathComponent("blocked-up.bin").path))
        }
        XCTAssertTrue(fm.fileExists(atPath: remoteMarker.path))

        // 上传：远端 part 是符号链接 → 拒绝，不跟随、不改目标、不删除链接。
        let secret = remoteLocal.appendingPathComponent("keep.txt")
        try Data("untouched".utf8).write(to: secret)
        let linkPart = remoteLocal.appendingPathComponent("link-up.bin.macxterm-part")
        try fm.createSymbolicLink(at: linkPart, withDestinationURL: secret)
        do {
            try await client.upload(local: uploadSource, remote: dir + "/link-up.bin", progress: nil)
            XCTFail("应拒绝符号链接形式的远端 part")
        } catch {
            XCTAssertFalse(fm.fileExists(atPath: remoteLocal.appendingPathComponent("link-up.bin").path))
        }
        XCTAssertEqual(try Data(contentsOf: secret), Data("untouched".utf8))
        let linkAttrs = try fm.attributesOfItem(atPath: linkPart.path)
        XCTAssertEqual(linkAttrs[.type] as? FileAttributeType, .typeSymbolicLink)
        client.disconnect()
    }

    func testSFTPPinnedNonPrimaryHostKeyIsRejected() async throws {
        let fixture = try enabled()
        defer { fixture.stop() }
        XCTAssertNotEqual(fixture.hostFingerprint, fixture.hostRSAFingerprint)
        let probeConfig = SSHConfig(host: "127.0.0.1", port: fixture.port, user: NSUserName(),
                                    authMethod: .privateKey(path: fixture.clientKey, passphrase: nil), timeout: 8)
        let scanned = try await SystemSSHSupport.fetchHostKeys(config: probeConfig)
        // 夹具同时提供 ed25519（首选）与 RSA 两个主机密钥，确认只信任首选密钥。
        XCTAssertEqual(scanned.count, 2)
        XCTAssertEqual(scanned.first?.fingerprint, fixture.hostFingerprint)
        XCTAssertTrue(scanned.contains { $0.fingerprint == fixture.hostRSAFingerprint })
        // RSA 私钥现已走纯 Swift NIOSSH：pinned 只 pin 非首选 RSA 主机密钥时，对服务器首选 ed25519 必须拒绝。
        let client = client(fixture, key: fixture.rsaKey)
        client.hostKeyPolicy = .pinned(fingerprints: [fixture.hostRSAFingerprint])
        client.hostKeyConfirmation = nil
        do {
            try await client.connect()
            XCTFail("pinned 只 pin 非首选密钥时应拒绝，而不是把它与未确认的首选混用")
        } catch {
            let rejected: Bool
            if case SftpError.hostKeyRejected = error {
                rejected = true
            } else if case SSHError.hostKeyRejected = error {
                rejected = true
            } else {
                rejected = false
            }
            XCTAssertTrue(rejected, "应报告主机密钥被拒绝，实际：\(error)")
        }
        XCTAssertFalse(client.isConnected)
    }
}
