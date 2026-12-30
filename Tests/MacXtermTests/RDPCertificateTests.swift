import Darwin
import Foundation
import XCTest
@testable import MacXterm

final class RDPCertificateTests: XCTestCase {
    // TPKT + X.224 CR + RDP_NEG_REQ（SSL | HYBRID），不得附带凭据或用户 Cookie。
    private let anonymousCRHex = "030000130ee000000000000100080003000000"

    private func tempDir(_ tag: String) throws -> String {
        let dir = NSTemporaryDirectory() + "MacXtermRDP-" + tag + "-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 协商模式：normal 单次回包；fragmented 把 CC 分两段发送；
    /// negotiationFailure 回 RDP_NEG_FAILURE；noNla 回 RSP 选择标准 RDP 安全（无 TLS/NLA）。
    private enum FixtureMode: String {
        case normal, fragmented, negotiationFailure = "negotiation-failure", noNla = "no-nla"
    }

    private struct FixtureConnection: Decodable {
        let preTlsHex: String
        let tls: String
        let tlsPayloadBytes: Int
    }

    private func runOpenSSL(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { XCTFail("openssl \(args.joined(separator: " ")) 失败"); return }
    }

    /// 自签 CA + 由该 CA 签发的服务器证书（CN=test-server，SAN 含 127.0.0.1 与 localhost）。
    private func certificates(dir: String) throws {
        let conf = dir + "/openssl.cnf"
        try "[req]\ndistinguished_name=dn\nx509_extensions=v3\n[dn]\nCN=test\n[v3]\nbasicConstraints=CA:TRUE\nkeyUsage=keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n"
            .write(toFile: conf, atomically: true, encoding: .utf8)
        try runOpenSSL(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", dir + "/ca.key",
                        "-out", dir + "/ca.pem", "-days", "1", "-config", conf, "-subj", "/CN=test-ca"])
        try runOpenSSL(["genrsa", "-out", dir + "/server.key", "2048"])
        try runOpenSSL(["req", "-new", "-key", dir + "/server.key", "-out", dir + "/server.csr",
                        "-subj", "/CN=test-server"])
        try "basicConstraints=CA:FALSE\nsubjectAltName=IP:127.0.0.1,DNS:localhost\nextendedKeyUsage=serverAuth\nkeyUsage=digitalSignature,keyEncipherment\n"
            .write(toFile: dir + "/ext", atomically: true, encoding: .utf8)
        try runOpenSSL(["x509", "-req", "-in", dir + "/server.csr", "-CA", dir + "/ca.pem",
                        "-CAkey", dir + "/ca.key", "-CAcreateserial", "-out", dir + "/server.pem",
                        "-days", "1", "-extfile", dir + "/ext"])
        try runOpenSSL(["x509", "-in", dir + "/ca.pem", "-outform", "DER", "-out", dir + "/ca.der"])
    }

    private func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { XCTFail("无法创建套接字"); return 0 }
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
        guard ok else { XCTFail("无法获取空闲端口"); return 0 }
        return UInt16(bigEndian: addr.sin_port)
    }

    private func startRDPFixture(dir: String, port: UInt16, mode: FixtureMode) throws -> Process {
        let script = dir + "/rdp_fixture.py"
        try """
        import itertools, json, socket, ssl, sys, time
        from pathlib import Path

        mode, folder = sys.argv[4], Path(sys.argv[5])
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(sys.argv[2], sys.argv[3])
        srv = socket.socket()
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(('127.0.0.1', int(sys.argv[1])))
        srv.listen()
        (folder / 'ready').touch()

        cc = bytes.fromhex('03 00 00 13 0e d0 00 00 12 34 00')
        for index in itertools.count():
            conn, _ = srv.accept()
            record = {'preTlsHex': '', 'tls': 'not-attempted', 'tlsPayloadBytes': -1}
            with conn:
                conn.settimeout(5)
                try:
                    request = b''
                    while len(request) < 19:
                        part = conn.recv(19 - len(request))
                        if not part:
                            break
                        request += part
                    record['preTlsHex'] = request.hex()
                    if mode == 'negotiation-failure':
                        conn.sendall(cc + bytes.fromhex('03 00 08 00 01 00 00 00'))
                    elif mode == 'no-nla':
                        conn.sendall(cc + bytes.fromhex('02 00 08 00 00 00 00 00'))
                    else:
                        hybrid = bytes.fromhex('02 0f 08 00 02 00 00 00')
                        if mode == 'fragmented':
                            conn.sendall(cc)
                            time.sleep(0.05)
                            conn.sendall(hybrid)
                        else:
                            conn.sendall(cc + hybrid)
                        with ctx.wrap_socket(conn, server_side=True) as tls:
                            record['tls'] = 'ok'
                            try:
                                record['tlsPayloadBytes'] = len(tls.recv(4096))
                            except ConnectionResetError:
                                record['tlsPayloadBytes'] = 0
                except OSError as exc:
                    record['tls'] = type(exc).__name__
            (folder / ('conn-%d.json' % index)).write_text(json.dumps(record))
        """.write(toFile: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script, String(port), dir + "/server.pem", dir + "/server.key", mode.rawValue, dir]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let ready = URL(fileURLWithPath: dir).appendingPathComponent("ready")
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: ready.path) {
            guard ContinuousClock.now < deadline else { XCTFail("RDP 夹具服务器未在期限内就绪"); break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return process
    }

    private func stopRDPFixture(_ process: Process) {
        if process.isRunning { process.terminate() }
        let deadline = ContinuousClock.now + .seconds(2)
        while process.isRunning && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    /// 等待夹具写出第 index 个连接记录；超时则记录失败并返回占位记录。
    private func fixtureConnection(_ dir: String, _ index: Int, timeout: TimeInterval = 6) -> FixtureConnection {
        let url = URL(fileURLWithPath: dir).appendingPathComponent("conn-\(index).json")
        let deadline = ContinuousClock.now + .seconds(timeout)
        while true {
            if let data = try? Data(contentsOf: url),
               let record = try? JSONDecoder().decode(FixtureConnection.self, from: data) {
                return record
            }
            if ContinuousClock.now >= deadline {
                XCTFail("夹具未在期限内写出连接 \(index) 的记录")
                return FixtureConnection(preTlsHex: "", tls: "missing", tlsPayloadBytes: -1)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// 成功探测的连接：只发送过精确的匿名 CR，TLS 握手完成且其后没有应用数据。
    private func assertProbeConnection(_ rec: FixtureConnection,
                                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(rec.preTlsHex, anonymousCRHex, "探测必须只发送匿名 X.224 CR/RDP_NEG_REQ",
                       file: file, line: line)
        XCTAssertEqual(rec.tls, "ok", "TLS 握手应完成", file: file, line: line)
        XCTAssertEqual(rec.tlsPayloadBytes, 0, "握手后不应发送任何应用数据", file: file, line: line)
    }

    /// /bin/sh 替身：校验 FreeRDP 参数与 stdin 密码，退出码指明失败位置。
    private func fakeClient(dir: String, host: String, port: UInt16, certArg: String) throws -> URL {
        let url = URL(fileURLWithPath: dir).appendingPathComponent("fake client")
        let fixture = """
        #!/bin/sh
        [ "$#" -eq 5 ] || exit 2
        [ "$1" = '/v:\(host):\(port)' ] || exit 21
        [ "$2" = '/u:user' ] || exit 22
        [ "$3" = '/sec:nla' ] || exit 23
        [ "$4" = '\(certArg)' ] || exit 24
        [ "$5" = '/from-stdin:force' ] || exit 25
        IFS= read -r line || exit 3
        [ "$line" = 'test value' ] || exit 4
        if IFS= read -r extra; then exit 5; fi
        exit 0
        """
        try fixture.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// openssl 独立计算夹具证书的 SHA256 指纹（小写冒号分隔）。
    private func certificateFingerprint(_ pem: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = ["x509", "-in", pem, "-noout", "-fingerprint", "-sha256"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { XCTFail("openssl 指纹计算失败"); return "" }
        return (String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "=", maxSplits: 1).last.map(String.init) ?? "").lowercased()
    }

    /// 用户接受例外后 FreeRDP 应收到的指纹绑定参数（单个组合参数）。
    private func boundCertArgument(_ fingerprint: String) -> String {
        "/cert:deny,fingerprint:sha256:" + fingerprint.filter { $0 != ":" }
    }

    private func waitExit(_ client: RDPClient) {
        let deadline = ContinuousClock.now + .seconds(5)
        while client.isRunning && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.01) }
    }

    private func endpoint(host: String, port: UInt16) throws -> DesktopEndpoint {
        try DesktopEndpoint(bookmark: BookmarkRecord(typeCode: 91,
                                                     fields: ["4", host, String(port), "user"],
                                                     tailGroups: []))
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        func set() { lock.lock(); stored = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private final class InfoBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: RDPCertificateInfo?
        func set(_ value: RDPCertificateInfo) { lock.lock(); stored = value; lock.unlock() }
        var value: RDPCertificateInfo? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    // MARK: - 例外文件

    func testExceptionPersistenceRoundtripAndPermissions() throws {
        let dir = try tempDir("exc")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("rdp-certificate-exceptions.json")
        let store = RDPCertificateExceptions(url: url)
        XCTAssertFalse(store.isSkipped(host: "10.0.0.1", port: 3389))
        try store.skip(host: "10.0.0.1", port: 3389, fingerprint: "aa:bb:cc")
        XCTAssertTrue(store.isSkipped(host: "10.0.0.1", port: 3389))
        XCTAssertFalse(store.isSkipped(host: "10.0.0.1", port: 3390))
        XCTAssertFalse(store.isSkipped(host: "10.0.0.2", port: 3389))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? Int) ?? -1, 0o600)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("fingerprint"))
        XCTAssertTrue(text.contains("skippedAt"))
        XCTAssertFalse(text.contains("password"))
        // 从磁盘重载仍然命中；主机键不区分大小写。
        let reloaded = RDPCertificateExceptions(url: url)
        XCTAssertTrue(reloaded.isSkipped(host: "10.0.0.1", port: 3389))
        try store.skip(host: "Host.Example", port: 3389, fingerprint: "dd:ee")
        XCTAssertTrue(RDPCertificateExceptions(url: url).isSkipped(host: "host.example", port: 3389))
        // 重置只清除对应主机+端口，文件保留。
        try reloaded.reset(host: "10.0.0.1", port: 3389)
        XCTAssertFalse(reloaded.isSkipped(host: "10.0.0.1", port: 3389))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(RDPCertificateExceptions(url: url).isSkipped(host: "10.0.0.1", port: 3389))
        XCTAssertTrue(RDPCertificateExceptions(url: url).isSkipped(host: "host.example", port: 3389))
    }

    func testMACXTERMHOMEIsolation() throws {
        let dir = try tempDir("home")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = ProcessInfo.processInfo.environment["MACXTERM_HOME"]
        setenv("MACXTERM_HOME", dir, 1)
        defer {
            if let original { setenv("MACXTERM_HOME", original, 1) }
            else { unsetenv("MACXTERM_HOME") }
        }
        // defaultURL() 在 MACXTERM_HOME 非空时指向该目录；仅核对路径，不读取用户真实配置。
        XCTAssertEqual(RDPCertificateExceptions.defaultURL().path, dir + "/rdp-certificate-exceptions.json")
        let store = RDPCertificateExceptions()
        XCTAssertEqual(store.url.path, dir + "/rdp-certificate-exceptions.json")
        try store.skip(host: "10.0.0.1", port: 3389, fingerprint: "aa:bb")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/rdp-certificate-exceptions.json"))
        // 重载（模拟重启）后记忆仍命中。
        XCTAssertTrue(RDPCertificateExceptions().isSkipped(host: "10.0.0.1", port: 3389))
        unsetenv("MACXTERM_HOME")
        // 未设置 MACXTERM_HOME 时只用 defaultURL() 核对路径构成，不构造存储、不读用户目录。
        let fallback = RDPCertificateExceptions.defaultURL()
        XCTAssertTrue(fallback.path.hasSuffix("/.macxterm/rdp-certificate-exceptions.json"))
        XCTAssertNotEqual(fallback.path, dir + "/rdp-certificate-exceptions.json")
    }

    // MARK: - 证书探测

    func testProbeSelfSignedUntrustedAndTrustedWithAnchor() async throws {
        let dir = try tempDir("probe")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try certificates(dir: dir)
        let port = try freePort()
        let server = try startRDPFixture(dir: dir, port: port, mode: .normal)
        defer { stopRDPFixture(server) }
        let info = try await RDPClient.probeCertificate(host: "127.0.0.1", port: port)
        XCTAssertFalse(info.trusted)
        XCTAssertEqual(info.host, "127.0.0.1")
        XCTAssertEqual(info.port, port)
        XCTAssertEqual(info.commonName ?? "", "test-server")
        let parts = info.sha256Fingerprint.split(separator: ":")
        XCTAssertEqual(parts.count, 32)
        for part in parts {
            XCTAssertEqual(part.count, 2)
            XCTAssertEqual(String(part).lowercased(), String(part))
        }
        XCTAssertFalse((info.failureReason ?? "").isEmpty)
        // 探测只发送匿名协商请求，握手后不发送任何数据。
        assertProbeConnection(fixtureConnection(dir, 0))
        // openssl 独立计算的 SHA256 指纹应一致（openssl 输出为大写）。
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = ["x509", "-in", dir + "/server.pem", "-noout", "-fingerprint", "-sha256"]
        let out = Pipe()
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let expected = (String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "=", maxSplits: 1).last.map(String.init) ?? "").lowercased()
        XCTAssertEqual(info.sha256Fingerprint, expected)
        // 指定信任锚后，同一证书应判为受信。
        let anchor = try Data(contentsOf: URL(fileURLWithPath: dir + "/ca.der"))
        let trusted = try await RDPClient.probeCertificate(host: "127.0.0.1", port: port, anchorDER: anchor)
        XCTAssertTrue(trusted.trusted)
        XCTAssertNil(trusted.failureReason)
        assertProbeConnection(fixtureConnection(dir, 1))
    }

    func testPromptSkipRemembersExceptionAndBindsFingerprint() async throws {
        let dir = try tempDir("skip")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try certificates(dir: dir)
        let port = try freePort()
        let server = try startRDPFixture(dir: dir, port: port, mode: .normal)
        defer { stopRDPFixture(server) }
        let certArg = boundCertArgument(try certificateFingerprint(dir + "/server.pem"))
        let store = RDPCertificateExceptions(url: URL(fileURLWithPath: dir)
            .appendingPathComponent("rdp-certificate-exceptions.json"))
        let client = try fakeClient(dir: dir, host: "127.0.0.1", port: port, certArg: certArg)
        let asked = Flag()
        let box = InfoBox()
        let first = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                        executable: client,
                                        certificatePrompt: { info in asked.set(); box.set(info); return true },
                                        exceptions: store, password: { "test value" })
        waitExit(first)
        XCTAssertEqual(first.exitStatus, 0)
        XCTAssertTrue(asked.isSet)
        let seen = box.value
        XCTAssertEqual(seen?.host ?? "", "127.0.0.1")
        XCTAssertEqual(seen?.port ?? 0, port)
        XCTAssertEqual(seen?.commonName ?? "", "test-server")
        XCTAssertFalse(seen?.trusted ?? true)
        XCTAssertTrue(store.isSkipped(host: "127.0.0.1", port: port))
        assertProbeConnection(fixtureConnection(dir, 0))
        // 例外已记住：仍探测核对指纹（一致不再提示），以指纹绑定参数启动。
        let second = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                         executable: client,
                                         certificatePrompt: { _ in
                                             XCTFail("已记住例外且指纹一致时不应再提示"); return false
                                         },
                                         exceptions: store, password: { "test value" })
        waitExit(second)
        XCTAssertEqual(second.exitStatus, 0)
        assertProbeConnection(fixtureConnection(dir, 1))
    }

    func testChangedCertificateFingerprintInvalidatesRememberedException() async throws {
        let dirA = try tempDir("certchange-a")
        let dirB = try tempDir("certchange-b")
        defer { try? FileManager.default.removeItem(atPath: dirA); try? FileManager.default.removeItem(atPath: dirB) }
        try certificates(dir: dirA)
        try certificates(dir: dirB)
        let port = try freePort()
        let serverA = try startRDPFixture(dir: dirA, port: port, mode: .normal)
        defer { stopRDPFixture(serverA) }
        let store = RDPCertificateExceptions(url: URL(fileURLWithPath: dirA)
            .appendingPathComponent("rdp-certificate-exceptions.json"))
        let infoA = try await RDPClient.probeCertificate(host: "127.0.0.1", port: port)
        let clientA = try fakeClient(dir: dirA, host: "127.0.0.1", port: port,
                                     certArg: boundCertArgument(infoA.sha256Fingerprint))
        let first = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                        executable: clientA,
                                        certificatePrompt: { _ in true },
                                        exceptions: store, password: { "test value" })
        waitExit(first)
        XCTAssertEqual(first.exitStatus, 0)
        XCTAssertTrue(store.matches(host: "127.0.0.1", port: port, fingerprint: infoA.sha256Fingerprint))
        stopRDPFixture(serverA)

        // 同一主机+端口换成新证书：旧例外不得静默沿用，必须重新提示。
        let serverB = try startRDPFixture(dir: dirB, port: port, mode: .normal)
        defer { stopRDPFixture(serverB) }
        let infoB = try await RDPClient.probeCertificate(host: "127.0.0.1", port: port)
        XCTAssertNotEqual(infoA.sha256Fingerprint, infoB.sha256Fingerprint, "两次生成的测试证书指纹应不同")
        let clientB = try fakeClient(dir: dirB, host: "127.0.0.1", port: port,
                                     certArg: boundCertArgument(infoB.sha256Fingerprint))
        let asked = Flag()
        do {
            _ = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                    executable: clientB,
                                    certificatePrompt: { _ in asked.set(); return false },
                                    exceptions: store, password: { "test value" })
            XCTFail("证书变更后拒绝必须抛 certificateRejected")
        } catch let error as RDPError {
            XCTAssertEqual(error, .certificateRejected)
        }
        XCTAssertTrue(asked.isSet, "证书指纹变化后应重新提示用户")
        XCTAssertFalse(store.matches(host: "127.0.0.1", port: port, fingerprint: infoB.sha256Fingerprint),
                       "拒绝新证书后不得记住新指纹")

        // 用户重新接受新证书后，例外更新为新指纹；再次连接不再提示。
        let accepted = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                           executable: clientB,
                                           certificatePrompt: { _ in true },
                                           exceptions: store, password: { "test value" })
        waitExit(accepted)
        XCTAssertEqual(accepted.exitStatus, 0)
        XCTAssertTrue(store.matches(host: "127.0.0.1", port: port, fingerprint: infoB.sha256Fingerprint))
        let third = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                        executable: clientB,
                                        certificatePrompt: { _ in
                                            XCTFail("新指纹已记住时不应再次提示"); return false
                                        },
                                        exceptions: store, password: { "test value" })
        waitExit(third)
        XCTAssertEqual(third.exitStatus, 0)
    }

    func testExceptionUpdatePreservesUnreadableContentsAndDoesNotCacheFailedWrite() throws {
        let dir = try tempDir("invalid-store")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("exceptions.json")
        let store = RDPCertificateExceptions(url: url)
        let interrupted = Data("{\"entries\":[".utf8)
        try interrupted.write(to: url)
        XCTAssertThrowsError(try store.skip(host: "example.test", port: 3389, fingerprint: "ab:cd"))
        XCTAssertFalse(store.isSkipped(host: "example.test", port: 3389))
        XCTAssertThrowsError(try store.reset(host: "example.test", port: 3389))
        XCTAssertEqual(try Data(contentsOf: url), interrupted)
    }

    func testExceptionFileWriteFailureDoesNotBypassChangedCertificate() async throws {
        let dir = try tempDir("readonly-exception")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try certificates(dir: dir)
        let port = try freePort()
        let server = try startRDPFixture(dir: dir, port: port, mode: .normal)
        defer { stopRDPFixture(server) }
        let roDir = URL(fileURLWithPath: dir).appendingPathComponent("readonly", isDirectory: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: false)
        let url = roDir.appendingPathComponent("rdp-certificate-exceptions.json")
        // 预置一个不匹配当前证书的例外，并把目录设为只读，使原子写盘必然失败。
        try #"{"entries":[{"host":"127.0.0.1","port":\#(port),"fingerprint":"aa:bb","skippedAt":"2026-01-01T00:00:00Z"}]}"#
            .write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roDir.path) }
        let store = RDPCertificateExceptions(url: url)
        XCTAssertTrue(store.isSkipped(host: "127.0.0.1", port: port))
        let client = try fakeClient(dir: dir, host: "127.0.0.1", port: port, certArg: "/cert:deny")
        do {
            _ = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                    executable: client,
                                    certificatePrompt: { _ in
                                        XCTFail("写盘失败应直接抛错，而不是进入证书确认分支")
                                        return false
                                    },
                                    exceptions: store, password: { "test value" })
            XCTFail("例外写盘失败时不得启动客户端")
        } catch {
            XCTAssertTrue(error is CocoaError || error is POSIXError)
        }
    }

    func testPromptRejectDoesNotReadPasswordOrSpawn() async throws {
        let dir = try tempDir("reject")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try certificates(dir: dir)
        let port = try freePort()
        let server = try startRDPFixture(dir: dir, port: port, mode: .normal)
        defer { stopRDPFixture(server) }
        let store = RDPCertificateExceptions(url: URL(fileURLWithPath: dir)
            .appendingPathComponent("rdp-certificate-exceptions.json"))
        let client = try fakeClient(dir: dir, host: "127.0.0.1", port: port, certArg: "/cert:deny")
        let asked = Flag()
        do {
            _ = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                    executable: client,
                                    certificatePrompt: { info in asked.set(); _ = info; return false },
                                    exceptions: store,
                                    password: { XCTFail("拒绝后不应读取密码"); return "" })
            XCTFail("应抛出 certificateRejected")
        } catch {
            XCTAssertEqual(error as? RDPError, .certificateRejected)
        }
        XCTAssertTrue(asked.isSet)
        XCTAssertFalse(store.isSkipped(host: "127.0.0.1", port: port))
        assertProbeConnection(fixtureConnection(dir, 0))
    }

    func testProbeFailureDoesNotReadPassword() async throws {
        let dir = try tempDir("fail")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let port = try freePort() // 无监听者，握手立即失败。
        let client = try fakeClient(dir: dir, host: "10.0.0.1", port: 3390, certArg: "/cert:deny")
        do {
            _ = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                    executable: client,
                                    certificatePrompt: { _ in XCTFail("探测失败时不应提示"); return true },
                                    exceptions: RDPCertificateExceptions(url: URL(fileURLWithPath: dir + "/skip.json")),
                                    password: { XCTFail("探测失败时不应读取密码"); return "" })
            XCTFail("应抛出 certificateProbeFailed")
        } catch {
            XCTAssertEqual(error as? RDPError, .certificateProbeFailed)
        }
    }

    func testFragmentedNegotiationResponseCompletesProbe() async throws {
        let dir = try tempDir("fragment")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try certificates(dir: dir)
        let port = try freePort()
        let server = try startRDPFixture(dir: dir, port: port, mode: .fragmented)
        defer { stopRDPFixture(server) }
        // CC 分成两段发送：客户端必须重组分片 PDU 才能完成协商与 TLS。
        let info = try await RDPClient.probeCertificate(host: "127.0.0.1", port: port)
        XCTAssertFalse(info.trusted)
        XCTAssertEqual(info.host, "127.0.0.1")
        XCTAssertEqual(info.port, port)
        XCTAssertEqual(info.commonName ?? "", "test-server")
        XCTAssertFalse((info.failureReason ?? "").isEmpty)
        assertProbeConnection(fixtureConnection(dir, 0))
    }

    func testNegotiationFailureDoesNotReadPasswordOrPrompt() async throws {
        let dir = try tempDir("negfail")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try certificates(dir: dir)
        let port = try freePort()
        let server = try startRDPFixture(dir: dir, port: port, mode: .negotiationFailure)
        defer { stopRDPFixture(server) }
        let store = RDPCertificateExceptions(url: URL(fileURLWithPath: dir)
            .appendingPathComponent("rdp-certificate-exceptions.json"))
        let client = try fakeClient(dir: dir, host: "127.0.0.1", port: port, certArg: "/cert:deny")
        do {
            _ = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                    executable: client,
                                    certificatePrompt: { _ in XCTFail("协商被拒绝时不应提示"); return true },
                                    exceptions: store,
                                    password: { XCTFail("协商被拒绝时不应读取密码"); return "" })
            XCTFail("应抛出 certificateProbeFailed")
        } catch {
            XCTAssertEqual(error as? RDPError, .certificateProbeFailed)
        }
        XCTAssertFalse(store.isSkipped(host: "127.0.0.1", port: port))
        // 请求确实到达夹具（合法匿名 CR），是服务端拒绝了协商；未进入 TLS。
        let rec = fixtureConnection(dir, 0)
        XCTAssertEqual(rec.preTlsHex, anonymousCRHex)
        XCTAssertEqual(rec.tls, "not-attempted")
    }

    func testServerWithoutNlaDoesNotReadPasswordOrPrompt() async throws {
        let dir = try tempDir("nonla")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try certificates(dir: dir)
        let port = try freePort()
        let server = try startRDPFixture(dir: dir, port: port, mode: .noNla)
        defer { stopRDPFixture(server) }
        let store = RDPCertificateExceptions(url: URL(fileURLWithPath: dir)
            .appendingPathComponent("rdp-certificate-exceptions.json"))
        let client = try fakeClient(dir: dir, host: "127.0.0.1", port: port, certArg: "/cert:deny")
        do {
            _ = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                    executable: client,
                                    certificatePrompt: { _ in XCTFail("不支持 NLA 时不应提示"); return true },
                                    exceptions: store,
                                    password: { XCTFail("不支持 NLA 时不应读取密码"); return "" })
            XCTFail("应抛出 certificateProbeFailed")
        } catch {
            XCTAssertEqual(error as? RDPError, .certificateProbeFailed)
        }
        XCTAssertFalse(store.isSkipped(host: "127.0.0.1", port: port))
        let rec = fixtureConnection(dir, 0)
        XCTAssertEqual(rec.preTlsHex, anonymousCRHex)
        XCTAssertEqual(rec.tls, "not-attempted")
    }

    func testAsyncInitWithoutPromptStaysStrict() async throws {
        let dir = try tempDir("strict")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let client = try fakeClient(dir: dir, host: "10.0.0.1", port: 3390, certArg: "/cert:deny")
        // prompt 为 nil：不探测（10.0.0.1 不可达也无妨），保持 /cert:deny。
        let session = try await RDPClient(endpoint: try endpoint(host: "10.0.0.1", port: 3390),
                                          executable: client, certificatePrompt: nil,
                                          exceptions: nil, password: { "test value" })
        waitExit(session)
        XCTAssertEqual(session.exitStatus, 0)
    }

    func testRememberedExceptionWithUnreachableServerStopsConnection() async throws {
        let dir = try tempDir("service-fail")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        // 例外已记住但探测不可达：必须停止，不得离线回退启动客户端。
        let port = try freePort() // 无监听者，握手立即失败。
        let client = try fakeClient(dir: dir, host: "127.0.0.1", port: port, certArg: "/cert:deny")
        let path = SessionPath(["b", "demo"])
        var service = SessionService()
        service.store.add(Session(path: path, name: "demo", kind: .rdp,
                                  conn: ConnectionParams(host: "127.0.0.1", port: port, user: "user")))
        let creds = MemoryCredentialStore()
        try creds.setSecret("test value", kind: .password, forSession: path.key)
        let store = RDPCertificateExceptions(url: URL(fileURLWithPath: dir)
            .appendingPathComponent("rdp-certificate-exceptions.json"))
        try store.skip(host: "127.0.0.1", port: port, fingerprint: "aa:bb")
        do {
            _ = try await service.startRDP(for: path, credentials: creds, executable: client,
                                             certificatePrompt: { _ in
                                                 XCTFail("探测失败时不应提示"); return false
                                             },
                                             exceptions: RDPCertificateExceptions(url: store.url))
            XCTFail("探测不可达时必须抛出 certificateProbeFailed")
        } catch {
            XCTAssertEqual(error as? RDPError, .certificateProbeFailed)
        }
    }

    func testSessionServiceAsyncStartRDPBindsRememberedFingerprint() async throws {
        let dir = try tempDir("service-bind")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try certificates(dir: dir)
        let port = try freePort()
        let server = try startRDPFixture(dir: dir, port: port, mode: .normal)
        defer { stopRDPFixture(server) }
        let fingerprint = try certificateFingerprint(dir + "/server.pem")
        let client = try fakeClient(dir: dir, host: "127.0.0.1", port: port, certArg: boundCertArgument(fingerprint))
        let path = SessionPath(["b", "demo"])
        var service = SessionService()
        service.store.add(Session(path: path, name: "demo", kind: .rdp,
                                  conn: ConnectionParams(host: "127.0.0.1", port: port, user: "user")))
        let creds = MemoryCredentialStore()
        try creds.setSecret("test value", kind: .password, forSession: path.key)
        let store = RDPCertificateExceptions(url: URL(fileURLWithPath: dir)
            .appendingPathComponent("rdp-certificate-exceptions.json"))
        try store.skip(host: "127.0.0.1", port: port, fingerprint: fingerprint)
        // 指纹一致：不提示，直接以指纹绑定参数启动。
        let session = try await service.startRDP(for: path, credentials: creds, executable: client,
                                                 certificatePrompt: { _ in
                                                     XCTFail("指纹一致时不应提示"); return false
                                                 },
                                                 exceptions: RDPCertificateExceptions(url: store.url))
        waitExit(session)
        XCTAssertEqual(session.exitStatus, 0)
    }

    func testRememberedExceptionWithTrustedCertificateStaysStrict() async throws {
        let dir = try tempDir("trusted")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try certificates(dir: dir)
        let port = try freePort()
        let server = try startRDPFixture(dir: dir, port: port, mode: .normal)
        defer { stopRDPFixture(server) }
        let store = RDPCertificateExceptions(url: URL(fileURLWithPath: dir)
            .appendingPathComponent("rdp-certificate-exceptions.json"))
        // 旧例外指纹与当前证书不符，但证书受信：严格 /cert:deny，不提示、不按例外降级。
        try store.skip(host: "127.0.0.1", port: port, fingerprint: "aa:bb")
        let client = try fakeClient(dir: dir, host: "127.0.0.1", port: port, certArg: "/cert:deny")
        let anchor = try Data(contentsOf: URL(fileURLWithPath: dir + "/ca.der"))
        let session = try await RDPClient(endpoint: try endpoint(host: "127.0.0.1", port: port),
                                          executable: client,
                                          certificatePrompt: { _ in
                                              XCTFail("受信证书不应提示"); return false
                                          },
                                          exceptions: store, trustedRootDER: anchor,
                                          password: { "test value" })
        waitExit(session)
        XCTAssertEqual(session.exitStatus, 0)
    }
}
