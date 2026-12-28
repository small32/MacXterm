import XCTest
import Foundation
import Darwin
import Crypto
import Security
import NIOCore
import NIOPosix
@testable import NIOSSH
@testable import MacXterm

/// 纯 Swift 自定义公钥认证的单元测试：RSA/agent 的 offer 构造、算法顺序、公钥 blob 与线格式，
/// 生成密钥（P-384/P-521/RSA 4096）的解析与独立验签，以及 ssh-agent 异步签名的非阻塞/超时/取消行为。
/// 实际握手签名由 `PureSwiftSSHSshdIntegrationTests` 用隔离 sshd 端到端覆盖。

/// 测试用线程安全值盒（跨 NIO event loop 与测试线程传递观测值）。
final class TestValueBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T

    init(_ value: T) { stored = value }

    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func update(_ body: (inout T) -> Void) {
        lock.lock()
        body(&stored)
        lock.unlock()
    }
}

/// 测试专用 AF_UNIX 假 agent：可固定延迟响应、静默挂起，或作为慢代理转发到隔离的真实 ssh-agent。
final class FakeAgentSocketServer: @unchecked Sendable {
    enum Behavior: Sendable {
        /// 读取完整请求后（可选仅对指定首字节类型的请求）等待 delay 秒，再回复固定 payload。
        case fixed(delay: TimeInterval, response: Data, delayedRequestType: UInt8?)
        /// 转发到真实 agent；对签名请求（首字节 13）延迟 signDelay 秒，nil 表示永不响应。
        case upstream(path: String, signDelay: TimeInterval?)
        /// 读取请求后不回复，直到 stop()。
        case silent
    }

    let socketPath: String
    private let behavior: Behavior
    private let listenFD: Int32
    private let state = NSCondition()
    private var running = true
    private var didStop = false
    private var threadFinished = false
    private var currentClientFD: Int32 = -1
    private var receivedSigns = 0
    private var workerThread: Thread?

    init(socketPath: String, behavior: Behavior) throws {
        self.socketPath = socketPath
        self.behavior = behavior
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.error("socket 创建失败") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw Self.error("socket 路径过长")
        }
        unlink(socketPath)
        withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
            ptr[0..<bytes.count].copyBytes(from: bytes)
            ptr[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlink(socketPath)
            throw Self.error("bind/listen 失败: \(String(cString: strerror(code)))")
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        self.listenFD = fd
        let thread = Thread { [weak self] in
            guard let self else { return }
            self.run()
        }
        self.workerThread = thread
        thread.start()
    }

    deinit { stop() }

    var signRequestCount: Int {
        state.lock()
        defer { state.unlock() }
        return receivedSigns
    }

    func stop() {
        state.lock()
        if didStop {
            state.unlock()
            return
        }
        didStop = true
        running = false
        let clientFD = currentClientFD
        state.broadcast()
        state.unlock()
        if clientFD >= 0 { shutdown(clientFD, SHUT_RDWR) }
        shutdown(listenFD, SHUT_RDWR)
        let joinDeadline = Date().addingTimeInterval(2)
        while Date() < joinDeadline {
            state.lock()
            let finished = threadFinished
            state.unlock()
            if finished { break }
            usleep(10_000)
        }
        close(listenFD)
        unlink(socketPath)
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "FakeAgentSocketServer", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func run() {
        while true {
            state.lock()
            let active = running
            state.unlock()
            if !active { break }
            var descriptor = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 40)
            if ready <= 0 { continue }
            var addr = sockaddr_un()
            var length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &length)
                }
            }
            if clientFD < 0 { continue }
            let flags = fcntl(clientFD, F_GETFL, 0)
            _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            state.lock()
            if !running {
                state.unlock()
                close(clientFD)
                break
            }
            currentClientFD = clientFD
            state.unlock()
            handle(clientFD: clientFD)
            state.lock()
            currentClientFD = -1
            state.unlock()
            close(clientFD)
        }
        state.lock()
        threadFinished = true
        state.unlock()
    }

    private func handle(clientFD: Int32) {
        guard let request = readFrame(fd: clientFD) else { return }
        state.lock()
        if request.first == 13 { receivedSigns += 1 }
        state.unlock()
        switch behavior {
        case .fixed(let delay, let response, let delayedType):
            if delayedType == nil || request.first == delayedType {
                waitWhileRunning(delay)
            }
            writeFrame(fd: clientFD, payload: response)
        case .upstream(let path, let signDelay):
            if request.first == 13 {
                if let signDelay {
                    waitWhileRunning(signDelay)
                } else {
                    waitUntilStopped()
                    return
                }
            }
            if let response = forward(request, to: path) {
                writeFrame(fd: clientFD, payload: response)
            }
        case .silent:
            waitUntilStopped()
        }
    }

    private func waitWhileRunning(_ interval: TimeInterval) {
        let deadline = Date().addingTimeInterval(interval)
        state.lock()
        while running {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            _ = state.wait(until: Date().addingTimeInterval(remaining))
        }
        state.unlock()
    }

    private func waitUntilStopped() {
        state.lock()
        while running {
            _ = state.wait(until: Date().addingTimeInterval(0.05))
        }
        state.unlock()
    }

    private func readExact(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var received = 0
        while received < count {
            let n = data.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return read(fd, base.advanced(by: received), count - received)
            }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return nil
            }
            received += n
        }
        return data
    }

    private func readFrame(fd: Int32) -> Data? {
        guard let header = readExact(fd: fd, count: 4) else { return nil }
        let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard length > 0, length <= 1 << 20 else { return nil }
        return readExact(fd: fd, count: length)
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private func writeFrame(fd: Int32, payload: Data) {
        var frame = Data()
        SSHWire.writeUInt32(UInt32(payload.count), to: &frame)
        frame.append(payload)
        _ = writeAll(fd: fd, data: frame)
    }

    private func forward(_ request: Data, to path: String) -> Data? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
            ptr[0..<bytes.count].copyBytes(from: bytes)
            ptr[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        var frame = Data()
        SSHWire.writeUInt32(UInt32(request.count), to: &frame)
        frame.append(request)
        guard writeAll(fd: fd, data: frame) else { return nil }
        guard let header = readExact(fd: fd, count: 4) else { return nil }
        let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard length > 0, length <= 1 << 20 else { return nil }
        return readExact(fd: fd, count: length)
    }
}

/// 构造假 agent 的 SIGN_RESPONSE（SSH_AGENT_SIGN_RESPONSE=14）线格式。
func fakeAgentSignResponse(algorithm: String, signatureBytes: Data) -> Data {
    var wrapped = Data()
    SSHWire.writeString(algorithm, to: &wrapped)
    SSHWire.writeString(signatureBytes, to: &wrapped)
    var response = Data([14])
    SSHWire.writeString(wrapped, to: &response)
    return response
}

final class PureSwiftSSHAuthTests: XCTestCase {
    private var tempDirectory: URL!
    private let sshKeygenURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-pureswift-auth-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func generateKey(name: String, type: String, bits: Int? = nil) throws -> URL {
        guard FileManager.default.isExecutableFile(atPath: sshKeygenURL.path) else {
            throw XCTSkip("ssh-keygen 不可用")
        }
        let url = tempDirectory.appendingPathComponent(name)
        var arguments = ["-q", "-t", type]
        if let bits { arguments += ["-b", String(bits)] }
        arguments += ["-N", "", "-f", url.path, "-C", "pureswift-auth@macxterm"]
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

    private func publicKeyBlob(of privateKeyURL: URL) throws -> Data {
        let text = try String(contentsOf: URL(fileURLWithPath: privateKeyURL.path + ".pub"), encoding: .utf8)
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }).map(String.init)
        guard parts.count >= 2, let blob = Data(base64Encoded: parts[1]) else { throw XCTSkip("ssh-keygen 公钥格式异常") }
        return blob
    }

    private func algorithmAndBlob(of key: NIOSSHPublicKey) -> (algorithm: String, blob: Data) {
        let parts = String(openSSHPublicKey: key).split(separator: " ").map(String.init)
        return (parts.first ?? "", Data(base64Encoded: parts.dropFirst().first ?? "") ?? Data())
    }

    private func publicKeyFields(of privateKeyURL: URL) throws -> (type: String, base64: String) {
        let text = try String(contentsOf: URL(fileURLWithPath: privateKeyURL.path + ".pub"), encoding: .utf8)
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }).map(String.init)
        guard parts.count >= 2 else { throw XCTSkip("ssh-keygen 公钥格式异常") }
        return (parts[0], parts[1])
    }

    private func sessionIdentifier() -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: 32)
        buffer.writeBytes((0..<32).map { UInt8($0) })
        return buffer
    }

    private func sshSignatureWire(_ signature: NIOSSHSignature) -> Data {
        var buffer = ByteBufferAllocator().buffer(capacity: 256)
        _ = buffer.writeSSHSignature(signature)
        return Data(buffer.readableBytesView)
    }

    private func paddedMPInt(_ value: Data, to length: Int) -> Data? {
        if value.count == length { return value }
        guard value.count < length else { return nil }
        return Data(repeating: 0, count: length - value.count) + value
    }

    private func makeRSAPublicSecKey(publicKeyBlob: Data) throws -> SecKey {
        var reader = SSHReader(publicKeyBlob)
        guard let type = reader.readString(), String(decoding: type, as: UTF8.self) == "ssh-rsa",
              let exponent = reader.readMPInt(), let modulus = reader.readMPInt() else {
            throw NSError(domain: "PureSwiftSSHAuthTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "ssh-rsa 公钥 blob 无效"])
        }
        // PKCS#1 RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }，与 SSH blob 的 e,n 顺序相反。
        let pkcs1 = SSHDER.sequence(SSHDER.integer(modulus) + SSHDER.integer(exponent))
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: modulus.count * 8
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(pkcs1) as CFData, attributes as CFDictionary, &error) else {
            let detail = error?.takeRetainedValue().localizedDescription ?? "未知错误"
            throw NSError(domain: "PureSwiftSSHAuthTests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "RSA 公钥导入失败: \(detail)"])
        }
        return key
    }

    private func verifyRSASignature(publicKey: SecKey, algorithm: String, payload: Data, signature: Data) -> Bool {
        let digest: Data
        let secAlgorithm: SecKeyAlgorithm
        switch algorithm {
        case "rsa-sha2-512":
            digest = Data(SHA512.hash(data: payload))
            secAlgorithm = .rsaSignatureDigestPKCS1v15SHA512
        case "rsa-sha2-256":
            digest = Data(SHA256.hash(data: payload))
            secAlgorithm = .rsaSignatureDigestPKCS1v15SHA256
        case "ssh-rsa":
            digest = Data(Insecure.SHA1.hash(data: payload))
            secAlgorithm = .rsaSignatureDigestPKCS1v15SHA1
        default:
            return false
        }
        var error: Unmanaged<CFError>?
        return SecKeyVerifySignature(publicKey, secAlgorithm, digest as CFData, signature as CFData, &error)
    }

    func testRSAAuthOffersUseRSAWireBlobAndTrySHA2First() throws {
        let url = try generateKey(name: "id_rsa", type: "rsa", bits: 2048)
        let parsed = try OpenSSHKey.parse(path: url.path)
        let rsa = try XCTUnwrap(parsed.rsaKey)
        var blobReader = SSHReader(rsa.publicKeyBlob)
        XCTAssertEqual(blobReader.readString().map { String(decoding: $0, as: UTF8.self) }, "ssh-rsa")
        XCTAssertEqual(rsa.publicKeyBlob, try publicKeyBlob(of: url))

        let offers = SSHConnection.rsaAuthOffers(rsa)
        let expectedAlgorithms = ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"]
        XCTAssertEqual(offers.count, expectedAlgorithms.count)
        for (offer, expected) in zip(offers, expectedAlgorithms) {
            guard case .privateKey(let request) = offer else {
                XCTFail("RSA offer 应为 privateKey，实际: \(offer)")
                continue
            }
            XCTAssertEqual(request.publicKey, request.privateKey.publicKey, "私钥应携带同一自定义公钥")
            let encoded = algorithmAndBlob(of: request.publicKey)
            XCTAssertEqual(encoded.algorithm, expected, "userauth 算法名应为 \(expected)")
            XCTAssertEqual(encoded.blob, rsa.publicKeyBlob, "公钥 blob 始终是 ssh-rsa 线格式")
            XCTAssertEqual(rsa.preferredSignatureAlgorithm(offered: [expected]), expected)
        }
    }

    func testAgentAuthOffersSelectAlgorithmsPerKeyAndSkipUnsupported() throws {
        let rsaURL = try generateKey(name: "agent_rsa", type: "rsa", bits: 2048)
        let edURL = try generateKey(name: "agent_ed", type: "ed25519")
        let rsaBlob = try publicKeyBlob(of: rsaURL)
        let edBlob = try publicKeyBlob(of: edURL)
        let fakeECDSA = Data("ecdsa-blob-placeholder".utf8)
        let keys: [SSHAgentClient.AgentKey] = [
            .init(algorithm: "ssh-rsa", blob: rsaBlob, comment: "rsa"),
            .init(algorithm: "ssh-ed25519", blob: edBlob, comment: "ed"),
            .init(algorithm: "sk-ssh-ed25519@openssh.com", blob: Data([0, 0, 0, 1]), comment: "sk"),
            .init(algorithm: "ecdsa-sha2-nistp256", blob: fakeECDSA, comment: "ec"),
            .init(algorithm: "ssh-dss", blob: Data([0, 0, 0, 1]), comment: "dss"),
        ]
        let client = SSHAgentClient(socketPath: "/tmp/mx-unused-test-agent.sock")
        let offers = SSHConnection.agentAuthOffers(client: client, keys: keys)
        let expected: [(String, Data)] = [
            ("rsa-sha2-512", rsaBlob), ("rsa-sha2-256", rsaBlob), ("ssh-rsa", rsaBlob),
            ("ssh-ed25519", edBlob),
            ("ecdsa-sha2-nistp256", fakeECDSA),
        ]
        XCTAssertEqual(offers.count, expected.count, "不支持的 agent 密钥类型应被跳过")
        for (offer, item) in zip(offers, expected) {
            guard case .privateKey(let request) = offer else {
                XCTFail("agent offer 应为 privateKey，实际: \(offer)")
                continue
            }
            XCTAssertEqual(request.publicKey, request.privateKey.publicKey)
            let encoded = algorithmAndBlob(of: request.publicKey)
            XCTAssertEqual(encoded.algorithm, item.0)
            XCTAssertEqual(encoded.blob, item.1)
        }
        XCTAssertTrue(SSHConnection.agentAuthOffers(client: client, keys: []).isEmpty)
    }

    // MARK: - ssh-agent 异步签名：event loop 非阻塞、超时与取消

    func testAgentSignerKeepsEventLoopResponsiveWhileAgentIsSlow() throws {
        let socketPath = "/tmp/mx-fake-slow-\(String(UUID().uuidString.prefix(8))).sock"
        let signatureBytes = Data([0xde, 0xad, 0xbe, 0xef, 0x01, 0x02])
        let delay: TimeInterval = 1.2
        let server = try FakeAgentSocketServer(
            socketPath: socketPath,
            behavior: .fixed(delay: delay,
                             response: fakeAgentSignResponse(algorithm: "ssh-ed25519", signatureBytes: signatureBytes),
                             delayedRequestType: nil))
        defer { server.stop() }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let client = SSHAgentClient(socketPath: socketPath, timeout: 5)
        let signer = SSHAgentSigner(client: client, timeout: 5)

        let timerBox = TestValueBox<Date?>(nil)
        let timerSemaphore = DispatchSemaphore(value: 0)
        let resultBox = TestValueBox<Result<Data, Error>?>(nil)
        let resultSemaphore = DispatchSemaphore(value: 0)
        let start = Date()
        _ = loop.scheduleTask(in: .milliseconds(120)) {
            timerBox.update { $0 = Date() }
            timerSemaphore.signal()
        }
        let future = signer.sign(blob: Data("ssh-ed25519-blob".utf8), data: Data("userauth-payload".utf8),
                                 algorithm: "ssh-ed25519", on: loop)
        future.whenComplete { result in
            resultBox.update { $0 = result }
            resultSemaphore.signal()
        }

        XCTAssertTrue(timerSemaphore.wait(timeout: .now() + 1.5) == .success,
                      "agent 签名阻塞期间，同一 event loop 上的定时器应按时触发")
        guard let timerFiredAt = timerBox.value else {
            XCTFail("定时器未记录触发时间")
            return
        }
        XCTAssertNil(resultBox.value, "定时器先触发时应仍在等待慢 agent 的签名结果")
        XCTAssertTrue(resultSemaphore.wait(timeout: .now() + 4) == .success, "慢 agent 延迟响应后签名应完成")
        let elapsed = Date().timeIntervalSince(start)
        let timerElapsed = timerFiredAt.timeIntervalSince(start)
        switch resultBox.value {
        case .success(let signature):
            var expected = Data()
            SSHWire.writeString("ssh-ed25519", to: &expected)
            SSHWire.writeString(signatureBytes, to: &expected)
            XCTAssertEqual(signature, expected, "后台签名结果应原样经 promise 回传")
        case .failure(let error):
            XCTFail("慢 agent 应在超时前完成签名，实际失败: \(error)")
        case .none:
            XCTFail("未收到签名结果")
        }
        XCTAssertLessThan(timerElapsed, 0.8, "event loop 定时器不得被慢 agent 签名阻塞（实测 \(timerElapsed)s）")
        XCTAssertTrue(elapsed >= delay * 0.9, "认证签名确实等待了慢 agent（实测 \(elapsed)s）")
        XCTAssertTrue(timerElapsed + 0.3 < elapsed, "定时器应先于签名完成触发：timer=\(timerElapsed)s total=\(elapsed)s")
        XCTAssertEqual(server.signRequestCount, 1, "应只向 agent 发出一次 SIGN_REQUEST")
    }

    func testAgentSignerTimesOutHungAgentWithoutBlockingOrDoubleCompletion() throws {
        let socketPath = "/tmp/mx-fake-hung-\(String(UUID().uuidString.prefix(8))).sock"
        let server = try FakeAgentSocketServer(socketPath: socketPath, behavior: .silent)
        defer { server.stop() }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        // socket 超时 10 秒故意长于 signer 超时 0.35 秒：验证超时由签名器自身保证，而不是依赖 socket 超时。
        let client = SSHAgentClient(socketPath: socketPath, timeout: 10)
        let signer = SSHAgentSigner(client: client, timeout: 0.35)

        let resultBox = TestValueBox<Result<Data, Error>?>(nil)
        let resultSemaphore = DispatchSemaphore(value: 0)
        let completionCount = TestValueBox(0)
        let timerSemaphore = DispatchSemaphore(value: 0)
        let start = Date()
        _ = loop.scheduleTask(in: .milliseconds(80)) { timerSemaphore.signal() }
        let future = signer.sign(blob: Data("blob".utf8), data: Data("payload".utf8),
                                 algorithm: "ssh-ed25519", on: loop)
        future.whenComplete { result in
            completionCount.update { $0 += 1 }
            resultBox.update { $0 = result }
            resultSemaphore.signal()
        }

        XCTAssertTrue(timerSemaphore.wait(timeout: .now() + 1) == .success, "挂起的 agent 不应阻塞 event loop 定时器")
        XCTAssertNil(resultBox.value, "签名器超时前不应提前完成")
        XCTAssertTrue(resultSemaphore.wait(timeout: .now() + 1.5) == .success, "无响应 agent 必须在签名器超时后返回失败")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 1.2, "超时应在约 0.35 秒内触发且不挂起（实测 \(elapsed)s）")
        switch resultBox.value {
        case .failure(let error as SSHError):
            XCTAssertEqual(error, .timeout, "卡死的 agent 应让签名以 SSHError.timeout 失败")
        case .failure(let error):
            XCTFail("超时应为 SSHError.timeout，实际: \(error)")
        default:
            XCTFail("无响应 agent 不应签名成功")
        }

        // 关闭假 agent 让后台阻塞调用返回：迟到结果不得再次完成 promise。
        server.stop()
        let settleSemaphore = DispatchSemaphore(value: 0)
        _ = loop.scheduleTask(in: .milliseconds(120)) { settleSemaphore.signal() }
        XCTAssertTrue(settleSemaphore.wait(timeout: .now() + 1) == .success)
        XCTAssertEqual(completionCount.value, 1, "promise 只能完成一次（超时后迟到结果应被丢弃）")
        XCTAssertEqual(server.signRequestCount, 1)

        // 取消后的签名器拒绝新请求并立即失败。
        signer.cancelPending()
        let rejectedBox = TestValueBox<Result<Data, Error>?>(nil)
        let rejectedSemaphore = DispatchSemaphore(value: 0)
        signer.sign(blob: Data("blob".utf8), data: Data("payload".utf8), algorithm: "ssh-ed25519", on: loop)
            .whenComplete { result in
                rejectedBox.update { $0 = result }
                rejectedSemaphore.signal()
            }
        XCTAssertTrue(rejectedSemaphore.wait(timeout: .now() + 1) == .success, "已关闭的签名器应立即拒绝新请求")
        switch rejectedBox.value {
        case .failure(let error as SSHError):
            guard case .authenticationFailed(let message) = error else {
                XCTFail("应报 authenticationFailed，实际: \(error)")
                return
            }
            XCTAssertTrue(message.contains("已取消") && message.contains("关闭"), "取消原因应明确，实际: \(message)")
        default:
            XCTFail("已关闭的签名器不应接受新请求")
        }
        let aliveSemaphore = DispatchSemaphore(value: 0)
        _ = loop.scheduleTask(in: .milliseconds(30)) { aliveSemaphore.signal() }
        XCTAssertTrue(aliveSemaphore.wait(timeout: .now() + 1) == .success, "超时/取消后 event loop 仍应存活可调度")
        XCTAssertEqual(completionCount.value, 1)
    }

    func testAgentSignerCancelPendingFailsInFlightSignature() throws {
        let socketPath = "/tmp/mx-fake-cancel-\(String(UUID().uuidString.prefix(8))).sock"
        let server = try FakeAgentSocketServer(socketPath: socketPath, behavior: .silent)
        defer { server.stop() }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let signer = SSHAgentSigner(client: SSHAgentClient(socketPath: socketPath, timeout: 10), timeout: 10)
        let states = TestValueBox<[SSHAgentSignState]>([])
        let stateSemaphore = DispatchSemaphore(value: 0)
        signer.onStateChange = { state in
            states.update { $0.append(state) }
            if case .cancelled = state { stateSemaphore.signal() }
        }
        let resultBox = TestValueBox<Result<Data, Error>?>(nil)
        let resultSemaphore = DispatchSemaphore(value: 0)
        let completionCount = TestValueBox(0)
        signer.sign(blob: Data("blob".utf8), data: Data("payload".utf8), algorithm: "ssh-ed25519", on: loop)
            .whenComplete { result in
                completionCount.update { $0 += 1 }
                resultBox.update { $0 = result }
                resultSemaphore.signal()
            }
        let deadline = Date().addingTimeInterval(2)
        while server.signRequestCount == 0 && Date() < deadline { usleep(10_000) }
        XCTAssertEqual(server.signRequestCount, 1, "后台队列应已把 SIGN_REQUEST 发给假 agent 并阻塞等待")

        let cancelStart = Date()
        signer.cancelPending()
        XCTAssertTrue(resultSemaphore.wait(timeout: .now() + 1) == .success, "cancelPending 应立即失败在途签名")
        let cancelElapsed = Date().timeIntervalSince(cancelStart)
        XCTAssertLessThan(cancelElapsed, 0.5, "取消不应等待阻塞中的 agent（实测 \(cancelElapsed)s）")
        switch resultBox.value {
        case .failure(let error as SSHError):
            guard case .authenticationFailed(let message) = error else {
                XCTFail("取消应报 authenticationFailed，实际: \(error)")
                return
            }
            XCTAssertTrue(message.contains("已取消") && message.contains("关闭"), "取消文案应明确，实际: \(message)")
        default:
            XCTFail("取消应让在途签名失败，实际: \(String(describing: resultBox.value))")
        }
        // 关闭底层 socket 让后台调用返回：结果被丢弃，不重复完成。
        server.stop()
        let settleSemaphore = DispatchSemaphore(value: 0)
        _ = loop.scheduleTask(in: .milliseconds(120)) { settleSemaphore.signal() }
        XCTAssertTrue(settleSemaphore.wait(timeout: .now() + 1) == .success)
        XCTAssertTrue(stateSemaphore.wait(timeout: .now() + 1) == .success, "取消应发布 cancelled 状态")
        XCTAssertEqual(states.value.first, .waiting(keyCount: 1, algorithm: "ssh-ed25519"))
        XCTAssertEqual(states.value.last, .cancelled)
        XCTAssertEqual(completionCount.value, 1, "取消后迟到的结果不得再次完成 promise")
    }

    // MARK: - vendored NIOSSH 异步 custom signer 入口

    func testVendorAsyncCustomSignerCompletesViaPromiseWithoutBlockingEventLoop() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        let expectedSignature = Data([0x11, 0x22, 0x33, 0x44, 0x55])
        let invokedOnEventLoop = TestValueBox<Bool?>(nil)
        let signingQueue = DispatchQueue(label: "mx.tests.vendor-async-signer")
        let privateKey = NIOSSHPrivateKey(publicKeyBlob: Data("fake-public-blob".utf8), algorithm: "ssh-ed25519") { payload, promise in
            invokedOnEventLoop.update { $0 = loop.inEventLoop }
            XCTAssertFalse(payload.isEmpty, "异步签名器应收到完整 userauth 待签名载荷")
            signingQueue.asyncAfter(deadline: .now() + 0.3) {
                promise.succeed(expectedSignature)
            }
        }
        let payload = UserAuthSignablePayload(sessionIdentifier: sessionIdentifier(), userName: "alice",
                                              serviceName: "ssh-connection", publicKey: privateKey.publicKey)
        let timerBox = TestValueBox<Date?>(nil)
        let timerSemaphore = DispatchSemaphore(value: 0)
        let resultBox = TestValueBox<Result<NIOSSHSignature, Error>?>(nil)
        let resultSemaphore = DispatchSemaphore(value: 0)
        let start = Date()
        _ = loop.scheduleTask(in: .milliseconds(60)) {
            timerBox.update { $0 = Date() }
            timerSemaphore.signal()
        }
        let future = privateKey.sign(payload, on: loop)
        future.whenComplete { result in
            resultBox.update { $0 = result }
            resultSemaphore.signal()
        }

        XCTAssertTrue(timerSemaphore.wait(timeout: .now() + 1) == .success, "异步 custom signer 等待期间 event loop 应可调度")
        XCTAssertNotNil(timerBox.value)
        XCTAssertNil(resultBox.value, "定时器触发时异步签名尚未完成，future 不应已 fulfilled")
        XCTAssertTrue(resultSemaphore.wait(timeout: .now() + 2) == .success)
        switch resultBox.value {
        case .success(let signature):
            guard case .custom(let bytes) = signature.backingSignature else {
                XCTFail("应返回 custom 签名")
                return
            }
            XCTAssertEqual(bytes, expectedSignature)
        case .failure(let error):
            XCTFail("异步签名应成功，实际: \(error)")
        case .none:
            XCTFail("未收到 future 结果")
        }
        XCTAssertEqual(invokedOnEventLoop.value, true, "异步 signer 应在发起请求的 event loop 上被调用")
        let elapsed = Date().timeIntervalSince(start)
        if let firedAt = timerBox.value {
            XCTAssertLessThan(firedAt.timeIntervalSince(start), 0.25, "event loop 定时器不应等待异步签名完成")
        }
        XCTAssertTrue(elapsed >= 0.25, "future 应等待 promise 完成（实测 \(elapsed)s）")

        // 失败路径：promise.fail 让认证 future 携带原错误失败。
        let failingKey = NIOSSHPrivateKey(publicKeyBlob: Data("fake-public-blob-2".utf8), algorithm: "ssh-ed25519") { _, promise in
            signingQueue.asyncAfter(deadline: .now() + 0.05) { promise.fail(SSHError.timeout) }
        }
        let failingPayload = UserAuthSignablePayload(sessionIdentifier: sessionIdentifier(), userName: "alice",
                                                     serviceName: "ssh-connection", publicKey: failingKey.publicKey)
        let failed = TestValueBox<Result<NIOSSHSignature, Error>?>(nil)
        let failedSemaphore = DispatchSemaphore(value: 0)
        failingKey.sign(failingPayload, on: loop).whenComplete { result in
            failed.update { $0 = result }
            failedSemaphore.signal()
        }
        XCTAssertTrue(failedSemaphore.wait(timeout: .now() + 1) == .success)
        switch failed.value {
        case .failure(let error as SSHError):
            XCTAssertEqual(error, .timeout)
        default:
            XCTFail("异步 signer 失败应传递到 future，实际: \(String(describing: failed.value))")
        }

        // 原有同步 custom signer API 保持兼容：仍可同步返回签名。
        let syncKey = NIOSSHPrivateKey(publicKeyBlob: Data("fake-public-blob-3".utf8), algorithm: "ssh-ed25519") { payload in
            XCTAssertFalse(payload.isEmpty)
            return expectedSignature
        }
        let syncPayload = UserAuthSignablePayload(sessionIdentifier: sessionIdentifier(), userName: "alice",
                                                  serviceName: "ssh-connection", publicKey: syncKey.publicKey)
        let syncSignature = try syncKey.sign(syncPayload)
        XCTAssertEqual(syncSignature, NIOSSHSignature(backingSignature: .custom(expectedSignature)))
    }

    // MARK: - 生成密钥覆盖：ECDSA P-384/P-521 与 RSA 4096

    func testGeneratedECDSAp384AndP521KeysParseAndSignaturesVerifyIndependently() throws {
        for (bits, name, expectedAlgorithm) in [(384, "id_ecdsa384", "ecdsa-sha2-nistp384"),
                                                (521, "id_ecdsa521", "ecdsa-sha2-nistp521")] {
            let url = try generateKey(name: name, type: "ecdsa", bits: bits)
            let parsed = try OpenSSHKey.parse(path: url.path)
            XCTAssertEqual(parsed.algorithm, bits == 384 ? .ecdsaP384 : .ecdsaP521)
            XCTAssertNil(parsed.rsaKey)
            guard let key = parsed.privateKey else {
                XCTFail("ECDSA P-\(bits) 应返回内置 NIOSSH 私钥")
                continue
            }
            let fields = try publicKeyFields(of: url)
            XCTAssertEqual(fields.type, expectedAlgorithm)
            XCTAssertEqual(String(openSSHPublicKey: key.publicKey), "\(fields.type) \(fields.base64)",
                           "P-\(bits) 解析后的公钥应与 ssh-keygen .pub 一致")
            XCTAssertEqual(try OpenSSHKey.load(path: url.path).publicKey, key.publicKey)

            let payload = UserAuthSignablePayload(sessionIdentifier: sessionIdentifier(), userName: "mx",
                                                  serviceName: "ssh-connection", publicKey: key.publicKey)
            let signature = try key.sign(payload)
            let wire = sshSignatureWire(signature)
            let payloadData = Data(payload.bytes.readableBytesView)

            var wireReader = SSHReader(wire)
            XCTAssertEqual(wireReader.readString().map { String(decoding: $0, as: UTF8.self) }, expectedAlgorithm,
                           "P-\(bits) SSH 签名算法名应与曲线一致")
            guard let signatureBlob = wireReader.readString() else {
                XCTFail("P-\(bits) 签名缺少 blob")
                continue
            }
            var blobReader = SSHReader(signatureBlob)
            guard let r = blobReader.readMPInt(), let s = blobReader.readMPInt() else {
                XCTFail("P-\(bits) ECDSA 签名应含 r/s 两个 mpint")
                continue
            }
            var publicReader = SSHReader(try publicKeyBlob(of: url))
            _ = publicReader.readString()
            _ = publicReader.readString()
            guard let publicPoint = publicReader.readString() else {
                XCTFail("P-\(bits) 公钥缺少点 Q")
                continue
            }

            if bits == 384 {
                guard let rBytes = paddedMPInt(r, to: 48), let sBytes = paddedMPInt(s, to: 48) else {
                    XCTFail("P-384 r/s 长度异常: \(r.count)/\(s.count)")
                    continue
                }
                let ecdsaSignature = try P384.Signing.ECDSASignature(rawRepresentation: rBytes + sBytes)
                let publicKey = try P384.Signing.PublicKey(x963Representation: publicPoint)
                XCTAssertTrue(publicKey.isValidSignature(ecdsaSignature, for: payloadData),
                              "P-384 签名应通过 CryptoKit 公钥独立验签")
                var tampered = payloadData
                tampered.append(0x5a)
                XCTAssertFalse(publicKey.isValidSignature(ecdsaSignature, for: tampered), "P-384 篡改载荷验签应失败")
            } else {
                guard let rBytes = paddedMPInt(r, to: 66), let sBytes = paddedMPInt(s, to: 66) else {
                    XCTFail("P-521 r/s 长度异常: \(r.count)/\(s.count)")
                    continue
                }
                let ecdsaSignature = try P521.Signing.ECDSASignature(rawRepresentation: rBytes + sBytes)
                let publicKey = try P521.Signing.PublicKey(x963Representation: publicPoint)
                XCTAssertTrue(publicKey.isValidSignature(ecdsaSignature, for: payloadData),
                              "P-521 签名应通过 CryptoKit 公钥独立验签")
                var tampered = payloadData
                tampered.append(0x5a)
                XCTAssertFalse(publicKey.isValidSignature(ecdsaSignature, for: tampered), "P-521 篡改载荷验签应失败")
            }
        }
    }

    func testGeneratedRSA4096KeyParsesAndSignaturesVerifyIndependently() throws {
        let url = try generateKey(name: "id_rsa4096", type: "rsa", bits: 4096)
        let parsed = try OpenSSHKey.parse(path: url.path)
        XCTAssertEqual(parsed.algorithm, .rsa)
        XCTAssertNil(parsed.privateKey)
        guard let rsa = parsed.rsaKey else {
            XCTFail("RSA 4096 应返回自定义 RSA 私钥")
            return
        }
        XCTAssertEqual(rsa.keySizeBits, 4096)
        let publicBlob = try publicKeyBlob(of: url)
        XCTAssertEqual(rsa.publicKeyBlob, publicBlob, "RSA 4096 公钥 blob 应与 ssh-keygen .pub 一致")
        let fields = try publicKeyFields(of: url)
        XCTAssertEqual(fields.type, "ssh-rsa")
        XCTAssertEqual(fields.base64, publicBlob.base64EncodedString())
        XCTAssertEqual(SSHConnection.rsaAuthOffers(rsa).count, 3, "RSA 4096 应提供 SHA-2 优先的三个算法 offer")

        let payload = Data("MacXterm pure Swift RSA-4096 rsa-sha2 verification payload".utf8)
        let publicKey = try makeRSAPublicSecKey(publicKeyBlob: publicBlob)
        for algorithm in ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"] {
            let signature = try rsa.signature(for: payload, algorithm: algorithm)
            var reader = SSHReader(signature)
            XCTAssertEqual(reader.readString().map { String(decoding: $0, as: UTF8.self) }, algorithm)
            guard let rawSignature = reader.readString() else {
                XCTFail("RSA 4096 \(algorithm) 缺少原始签名")
                continue
            }
            XCTAssertEqual(rawSignature.count, 512, "RSA 4096 签名应为 512 字节")
            XCTAssertTrue(verifyRSASignature(publicKey: publicKey, algorithm: algorithm, payload: payload,
                                             signature: rawSignature),
                          "RSA 4096 \(algorithm) 签名应通过 Security 公钥独立验签")
            var tampered = payload
            tampered.append(0x00)
            XCTAssertFalse(verifyRSASignature(publicKey: publicKey, algorithm: algorithm, payload: tampered,
                                              signature: rawSignature),
                           "RSA 4096 \(algorithm) 篡改载荷验签应失败")
        }
    }
}
