import XCTest
import Foundation
import Crypto
import NIOSSH
@testable import MacXterm

/// 纯 Swift bcrypt 加密私钥解密：KDF 已知答案、AES-256-CTR 已知答案，
/// 以及用系统 ssh-keygen 在临时目录生成的 Ed25519/ECDSA/RSA 加密私钥与明文对照。
final class PureSwiftSSHBCryptTests: XCTestCase {
    private var tempDirectory: URL!
    private let sshKeygenURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-pureswift-bcrypt-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func bytes(_ hex: String) -> [UInt8] {
        var result: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            result.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return result
    }

    @discardableResult
    private func generateKey(name: String, type: String, passphrase: String = "",
                             bits: Int? = nil, cipher: String? = nil) throws -> URL {
        guard FileManager.default.isExecutableFile(atPath: sshKeygenURL.path) else {
            throw XCTSkip("ssh-keygen 不可用")
        }
        let url = tempDirectory.appendingPathComponent(name)
        var arguments = ["-q", "-t", type]
        if let bits { arguments += ["-b", String(bits)] }
        if let cipher { arguments += ["-Z", cipher] }
        arguments += ["-N", passphrase, "-f", url.path, "-C", "pureswift@macxterm"]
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

    /// 复制加密私钥并用 ssh-keygen 去掉口令，得到与加密私钥同一密钥材料的明文对照件。
    private func plaintextCopy(of encryptedURL: URL, passphrase: String, name: String) throws -> URL {
        let plainURL = tempDirectory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: encryptedURL, to: plainURL)
        let process = Process()
        process.executableURL = sshKeygenURL
        process.arguments = ["-q", "-p", "-P", passphrase, "-N", "", "-f", plainURL.path]
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = tempDirectory.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw XCTSkip("ssh-keygen 无法移除测试密钥口令（状态码 \(process.terminationStatus)）: \(message)")
        }
        return plainURL
    }

    private func publicKeyFields(of privateKeyURL: URL) throws -> (type: String, base64: String) {
        let text = try String(contentsOf: URL(fileURLWithPath: privateKeyURL.path + ".pub"), encoding: .utf8)
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }).map(String.init)
        guard parts.count >= 2 else { throw XCTSkip("ssh-keygen 公钥格式异常") }
        return (parts[0], parts[1])
    }

    private func assertKeyLoadFailed(_ expression: @autoclosure () throws -> OpenSSHKey.ParsedKey,
                                     file: StaticString = #filePath, line: UInt = #line,
                                     _ validate: (String) -> Void) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            guard case SSHError.keyLoadFailed(let message) = error else {
                XCTFail("应抛 SSHError.keyLoadFailed，实际: \(error)", file: file, line: line)
                return
            }
            validate(message)
        }
    }

    // MARK: - 原语已知答案

    /// 向量来自 OpenBSD 参考实现（经 Go x/crypto bcrypt_pbkdf golden 测试核对）。
    func testBcryptPBKDFKnownAnswerVectors() throws {
        let vectors: [(rounds: Int, password: String, salt: String, expected: String)] = [
            (12, "password", "salt",
             "1ae42c05d487bc02f64921a4ebe4ea93bcacfe135fda99974c06b7b01fae149a"),
            (3, "passwordy\u{0}PASSWORD\u{0}", "salty\u{0}SALT\u{0}",
             "7f310bd3e78c3280c59ce4595211a2928e8d4ec744c1ed2efc9f764e3388e0ad"),
            (8, "секретное слово", "посолить немножко",
             "8df43fc6fe131fc47f0c9e39224bd94c70b6fcc8ee8135faddf61156e6cb2733ea765f315a3e1e4afc35bf8687d189254c1e05a6fe80c0617f9183d67260d6a115c6c94e3603e2303fbb43a76a64523ffda686b1d4518543"),
        ]
        for vector in vectors {
            let derived = try OpenSSHBcrypt.bcryptPBKDF(
                passphrase: Array(vector.password.utf8), salt: Array(vector.salt.utf8),
                rounds: vector.rounds, keyLength: vector.expected.count / 2)
            XCTAssertEqual(derived, bytes(vector.expected), "rounds=\(vector.rounds)")
        }
        // 48 字节（key || iv）输出长度与非线性交错。
        let derived48 = try OpenSSHBcrypt.bcryptPBKDF(
            passphrase: Array("password".utf8), salt: Array("salt".utf8), rounds: 12, keyLength: 48)
        XCTAssertEqual(derived48.count, 48)

        XCTAssertThrowsError(try OpenSSHBcrypt.bcryptPBKDF(passphrase: [1], salt: [2], rounds: 0, keyLength: 32))
        XCTAssertThrowsError(try OpenSSHBcrypt.bcryptPBKDF(passphrase: [], salt: [2], rounds: 1, keyLength: 32))
        XCTAssertThrowsError(try OpenSSHBcrypt.bcryptPBKDF(passphrase: [1], salt: [], rounds: 1, keyLength: 32))
        XCTAssertThrowsError(try OpenSSHBcrypt.bcryptPBKDF(passphrase: [1], salt: [2], rounds: 1, keyLength: 0))
        XCTAssertThrowsError(try OpenSSHBcrypt.bcryptPBKDF(passphrase: [1], salt: [2], rounds: 1, keyLength: 1025))
    }

    /// 期望密文由系统 OpenSSL（LibreSSL 3.3.6）`enc -aes-256-ctr` 生成，覆盖整块、进位与计数器高位。
    func testAES256CTRKnownAnswerVectors() throws {
        let plain = Data((0..<64).map { UInt8(($0 * 7 + 3) & 0xff) })
        let cases: [(key: String, iv: String, expected: String)] = [
            ((0..<32).map { String(format: "%02x", $0) }.joined(),
             (0..<16).map { String(format: "%02x", $0) }.joined(),
             "5964154f17dd5ca2cb6c1c6d559dc3fe1389915d4c13c5f9fea44291b52bf513ff8f86a3c5c3c1b0a0c32295d22f82dec591661a47e6da6be2d2c4b05eca58e1"),
            ("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
             "000102030405060708090a0b0c0d0eff",
             "11a9f8abb1d8da7eea3cb5349c44023adea1ed883c790deccd692c3952c90a81a367acbfe62e6c330cc985d96d7687aee77f183c1c48adbac88f5ac414094a2c"),
            ("ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100",
             "00000000000000000000000000000000",
             "a4d08019b1199a1624ca724b08ccad7e6dc3934316f229ff6899725d65b63e37260594d0589572b9fa1ef87f75afa6db325594e97bcc614cc75337105dfe7001"),
        ]
        for vector in cases {
            let key = Data(bytes(vector.key))
            let iv = Data(bytes(vector.iv))
            let ciphertext = try OpenSSHBcrypt.aes256CTR(key: key, iv: iv, data: plain)
            XCTAssertEqual(ciphertext, Data(bytes(vector.expected)))
            XCTAssertEqual(try OpenSSHBcrypt.aes256CTR(key: key, iv: iv, data: ciphertext), plain)
        }
        // 非整块长度：只取前 37 字节密钥流。
        let key = Data((0..<32).map { UInt8($0) })
        let iv = Data((0..<16).map { UInt8($0) })
        let short = try OpenSSHBcrypt.aes256CTR(key: key, iv: iv, data: plain.prefix(37))
        XCTAssertEqual(short, Data(Data(bytes(cases[0].expected)).prefix(37)))

        XCTAssertThrowsError(try OpenSSHBcrypt.aes256CTR(key: Data(repeating: 0, count: 31), iv: iv, data: plain))
        XCTAssertThrowsError(try OpenSSHBcrypt.aes256CTR(key: key, iv: Data(repeating: 0, count: 15), data: plain))
    }

    // MARK: - 加密私钥解析

    func testBcryptEncryptedEd25519ECDSARSAKeysDecryptAndMatchPlaintext() throws {
        // Ed25519：口令含非 ASCII 字符，验证 UTF-8 口令字节；明文对照件由同一加密私钥去口令得到。
        let edPass = "ed-口令-Passphrase-42"
        let edEncryptedURL = try generateKey(name: "ed_enc", type: "ed25519", passphrase: edPass)
        let edPlainURL = try plaintextCopy(of: edEncryptedURL, passphrase: edPass, name: "ed_plain")
        let edPlain = try OpenSSHKey.parse(path: edPlainURL.path)
        let edEncrypted = try OpenSSHKey.parse(path: edEncryptedURL.path, passphrase: edPass)
        XCTAssertEqual(edEncrypted.algorithm, .ed25519)
        let edPlainKey = try XCTUnwrap(edPlain.privateKey)
        let edEncryptedKey = try XCTUnwrap(edEncrypted.privateKey)
        XCTAssertEqual(edEncryptedKey.publicKey, edPlainKey.publicKey)
        let edFields = try publicKeyFields(of: edEncryptedURL)
        XCTAssertEqual(edFields.type, "ssh-ed25519")
        XCTAssertEqual(String(openSSHPublicKey: edEncryptedKey.publicKey), "\(edFields.type) \(edFields.base64)")
        // load(path:passphrase:) 同样可用。
        XCTAssertEqual(try OpenSSHKey.load(path: edEncryptedURL.path, passphrase: edPass).publicKey, edPlainKey.publicKey)

        // ECDSA P-256。
        let ecPass = "ecdsa-passphrase"
        let ecEncryptedURL = try generateKey(name: "ec_enc", type: "ecdsa", passphrase: ecPass, bits: 256)
        let ecPlainURL = try plaintextCopy(of: ecEncryptedURL, passphrase: ecPass, name: "ec_plain")
        let ecPlain = try OpenSSHKey.parse(path: ecPlainURL.path)
        let ecEncrypted = try OpenSSHKey.parse(path: ecEncryptedURL.path, passphrase: ecPass)
        XCTAssertEqual(ecEncrypted.algorithm, .ecdsaP256)
        let ecPlainKey = try XCTUnwrap(ecPlain.privateKey)
        let ecEncryptedKey = try XCTUnwrap(ecEncrypted.privateKey)
        XCTAssertEqual(ecEncryptedKey.publicKey, ecPlainKey.publicKey)
        let ecFields = try publicKeyFields(of: ecEncryptedURL)
        XCTAssertEqual(ecFields.type, "ecdsa-sha2-nistp256")
        XCTAssertEqual(String(openSSHPublicKey: ecEncryptedKey.publicKey), "\(ecFields.type) \(ecFields.base64)")

        // RSA：解密后走现有 OpenSSH 解析，PKCS#1 v1.5 签名具有确定性，可与同一密钥的明文件逐字节对照。
        let rsaPass = "rsa-passphrase"
        let rsaEncryptedURL = try generateKey(name: "rsa_enc", type: "rsa", passphrase: rsaPass, bits: 2048)
        let rsaPlainURL = try plaintextCopy(of: rsaEncryptedURL, passphrase: rsaPass, name: "rsa_plain")
        let rsaPlain = try OpenSSHKey.parse(path: rsaPlainURL.path)
        let rsaEncrypted = try OpenSSHKey.parse(path: rsaEncryptedURL.path, passphrase: rsaPass)
        XCTAssertEqual(rsaEncrypted.algorithm, .rsa)
        XCTAssertNil(rsaEncrypted.privateKey)
        let plainRSA = try XCTUnwrap(rsaPlain.rsaKey)
        let encryptedRSA = try XCTUnwrap(rsaEncrypted.rsaKey)
        XCTAssertEqual(encryptedRSA.publicKeyBlob, plainRSA.publicKeyBlob)
        XCTAssertEqual(encryptedRSA.keySizeBits, 2048)
        let rsaFields = try publicKeyFields(of: rsaEncryptedURL)
        XCTAssertEqual(rsaFields.type, "ssh-rsa")
        XCTAssertEqual(encryptedRSA.publicKeyBlob.base64EncodedString(), rsaFields.base64)
        let payload = Data("MacXterm pure Swift bcrypt RSA payload".utf8)
        for algorithm in ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"] {
            let plainSignature = try plainRSA.signature(for: payload, algorithm: algorithm)
            let encryptedSignature = try encryptedRSA.signature(for: payload, algorithm: algorithm)
            XCTAssertEqual(encryptedSignature, plainSignature, "RSA 签名应与明文私钥一致: \(algorithm)")
        }
    }

    func testWrongOrMissingPassphraseReportsClearChineseError() throws {
        let passphrase = "correct-passphrase-口令"
        let cases: [(name: String, type: String, bits: Int?)] = [
            ("wrong_ed", "ed25519", nil),
            ("wrong_ec", "ecdsa", 256),
            ("wrong_rsa", "rsa", 2048),
        ]
        for item in cases {
            let url = try generateKey(name: item.name, type: item.type, passphrase: passphrase, bits: item.bits)
            assertKeyLoadFailed(try OpenSSHKey.parse(path: url.path, passphrase: "definitely-wrong")) { message in
                XCTAssertTrue(message.contains("口令") && (message.contains("错误") || message.contains("不正确")),
                              "错误口令应明确提示，实际: \(message)")
                XCTAssertFalse(message.contains("暂不支持"), "错误口令不应被误判为未实现能力")
                XCTAssertFalse(message.contains("未实现"))
            }
            assertKeyLoadFailed(try OpenSSHKey.parse(path: url.path, passphrase: nil)) { message in
                XCTAssertTrue(message.contains("需要提供口令"), "缺少口令应明确提示，实际: \(message)")
            }
            assertKeyLoadFailed(try OpenSSHKey.parse(path: url.path, passphrase: "")) { message in
                XCTAssertTrue(message.contains("需要提供口令"), "空口令应明确提示，实际: \(message)")
            }
            // 错误口令绝不能产出任何可用密钥材料。
            XCTAssertThrowsError(try OpenSSHKey.load(path: url.path, passphrase: "definitely-wrong")) { error in
                guard case SSHError.keyLoadFailed = error else {
                    return XCTFail("load 应抛 keyLoadFailed，实际: \(error)")
                }
            }
        }
    }

    func testOtherBcryptCipherKeepsSystemFallback() throws {
        let passphrase = "cbc-passphrase"
        let url = try generateKey(name: "cbc_ed", type: "ed25519", passphrase: passphrase, cipher: "aes256-cbc")
        assertKeyLoadFailed(try OpenSSHKey.parse(path: url.path, passphrase: passphrase)) { message in
            XCTAssertTrue(message.contains("暂不支持") && message.contains("bcrypt") && message.contains("aes256-cbc"),
                          "非 aes256-ctr 应明确报告暂不支持并保留回退，实际: \(message)")
        }
        let method = SSHAuthMethod.privateKey(path: url.path, passphrase: passphrase)
        XCTAssertEqual(SystemSSHSupport.systemSSHAuthentication(for: method),
                       .encryptedPrivateKey(path: url.path, passphrase: passphrase))
        XCTAssertTrue(SystemSSHSupport.requiresSystemSSH(method))
        XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: url.path, passphrase: nil)))
    }
}
