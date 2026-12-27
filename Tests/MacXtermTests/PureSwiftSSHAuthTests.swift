import XCTest
import Foundation
import NIOSSH
@testable import MacXterm

/// 纯 Swift 自定义公钥认证的单元测试：RSA/agent 的 offer 构造、算法顺序、公钥 blob 与线格式。
/// 实际握手签名由 `PureSwiftSSHSshdIntegrationTests` 用隔离 sshd 端到端覆盖。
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
}
