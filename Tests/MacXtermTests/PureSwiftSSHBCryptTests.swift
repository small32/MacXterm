import XCTest
import Foundation
import Crypto
import NIOSSH
@testable import MacXterm

/// 纯 Swift bcrypt 加密私钥解密：KDF 已知答案，AES-128/192/256-CTR 已知答案（OpenSSL 对照），
/// AES-128/192/256-CBC + PKCS#7 已知答案与非法填充拒绝，以及用系统 ssh-keygen 在临时目录生成的
/// Ed25519/ECDSA/RSA、新 cipher 与仅系统 ssh 可解 cipher 的对照。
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

    /// 读取 openssh-key-v1 头部的 cipher 字段，确认 ssh-keygen 实际按请求的加密算法生成。
    private func headerCipher(ofPrivateKeyURL url: URL) throws -> String {
        let text = try String(contentsOf: url, encoding: .utf8)
        let base64 = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .filter { !$0.hasPrefix("-----") }.joined()
        guard let payload = Data(base64Encoded: base64) else { throw XCTSkip("ssh-keygen 私钥 base64 异常") }
        var reader = SSHReader(payload)
        let magic = Array("openssh-key-v1\u{0}".utf8)
        guard reader.readBytes(count: magic.count) != nil, let cipher = reader.readString() else {
            throw XCTSkip("ssh-keygen 私钥头部异常")
        }
        return String(decoding: cipher, as: UTF8.self)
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

    /// 期望密文由系统 OpenSSL（LibreSSL 3.3.6）`enc -aes-128-ctr/-aes-192-ctr` 生成。
    func testAES128And192CTRKnownAnswerVectorsMatchOpenSSL() throws {
        let plain = Data((0..<64).map { UInt8(($0 * 7 + 3) & 0xff) })
        let ivHex = "000102030405060708090a0b0c0d0e0f"
        let cases: [(keyHex: String, expectedHex: String)] = [
            ("000102030405060708090a0b0c0d0e0f",
             "099e1aad5e48dd71ca81dd08910d8f3671196d1ce98eef32316844cf8c6ada00"
                + "f9c7654bee1aa8eca6e0e17dfb17a90b1e51cabaf629e283e9b1bdc8e01b66b2"),
            ("000102030405060708090a0b0c0d0e0f1011121314151617",
             "036aaee659a5668ce11eb0f648ac45c25a8de2602ee35b1b0ee62d49d54a9029"
                + "b02de1010322f1f5806db1070cffa9634017716c6256c1dca544b8782cfc3595"),
        ]
        let iv = Data(bytes(ivHex))
        for (index, vector) in cases.enumerated() {
            let key = Data(bytes(vector.keyHex))
            let expected = Data(bytes(vector.expectedHex))
            let ciphertext = try OpenSSHBcrypt.aesCTR(key: key, iv: iv, data: plain)
            XCTAssertEqual(ciphertext, expected, "AES-\(index == 0 ? 128 : 192)-CTR 应与 OpenSSL 一致")
            XCTAssertEqual(try OpenSSHBcrypt.aesCTR(key: key, iv: iv, data: ciphertext), plain, "CTR 往返解密")
            XCTAssertEqual(try OpenSSHBcrypt.aesCTR(key: key, iv: iv, data: Data()), Data(), "空输入应返回空输出")
            // 非整块长度只取前 37 字节密钥流。
            XCTAssertEqual(try OpenSSHBcrypt.aesCTR(key: key, iv: iv, data: plain.prefix(37)),
                           expected.prefix(37), "AES-CTR 非整块长度")
        }
        for badLength in [0, 15, 17, 23, 31, 33] {
            XCTAssertThrowsError(try OpenSSHBcrypt.aesCTR(key: Data(repeating: 0, count: badLength), iv: iv, data: plain),
                                 "AES-CTR 应拒绝 \(badLength) 字节 key")
        }
        XCTAssertThrowsError(try OpenSSHBcrypt.aesCTR(key: Data(repeating: 0, count: 16),
                                                      iv: Data(repeating: 0, count: 15), data: plain))
        XCTAssertThrowsError(try OpenSSHBcrypt.aesCTR(key: Data(repeating: 0, count: 16),
                                                      iv: Data(repeating: 0, count: 17), data: plain))
    }

    /// `aesCBCPKCS7Decrypt` 的严格 PKCS#7 原语测试：合法填充必须还原明文，非法填充必须报错。
    /// （真实 OpenSSH 10.5p1 的 openssh-key-v1 CBC 私钥尾部使用非 PKCS#7 填充，互操作兼容路径见
    /// `decryptPrivateKeyBlock` 与下方真实 ssh-keygen 新 cipher 解密测试；两者不能混为一谈。）
    /// CBC 密文与空明文整块填充密文由系统 OpenSSL `enc -aes-{128,192,256}-cbc`（默认 PKCS#7）生成；
    /// 非法填充密文由 `enc -aes-128-cbc -nopad` 对特定单块加密生成。LibreSSL 3.3.6。
    func testAESCBCDecryptsPKCS7AndRejectsInvalidPadding() throws {
        let message = Data("MacXterm OpenSSH bcrypt CBC PKCS#7 vector".utf8)
        let ivHex = "000102030405060708090a0b0c0d0e0f"
        let iv = Data(bytes(ivHex))
        let vectors: [(keyHex: String, ciphertextHex: String, emptyCiphertextHex: String)] = [
            ("000102030405060708090a0b0c0d0e0f",
             "2f35c25c17819284a4b1442ccd520a6f578b3cbd2249695a960bab3db8cb5567fe304d7f7781fe78b3dbb60948880118",
             "07feef74e1d5036e900eee118e949293"),
            ("000102030405060708090a0b0c0d0e0f1011121314151617",
             "428774823d02947fafb19f43a2bf9d92f83fb5c6982dfd11835e46b56c5be0baefd8262d56a509a50d139a68ca06b89d",
             "93ae3b7f9fc2e8159d05a6a9f5e24f2d"),
            ("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
             "c21ef0a00e9b2ca95dc2d0bc7884a72ed4e9a75430f6b46295cd6fcbe816cb758c1bdb3fa7218f9e76733970910081df",
             "e9c3ef8ab23453e6f0749cd636e7a88e"),
        ]
        for (index, vector) in vectors.enumerated() {
            let key = Data(bytes(vector.keyHex))
            let ciphertext = Data(bytes(vector.ciphertextHex))
            XCTAssertEqual(try OpenSSHBcrypt.aesCBCPKCS7Decrypt(key: key, iv: iv, data: ciphertext), message,
                           "AES-\((index + 2) * 64)-CBC PKCS#7 解密应还原消息")
            // 空明文在 OpenSSL 中加密为一整块 0x10 填充，解密后应严格还原为空。
            let emptyPlain = try OpenSSHBcrypt.aesCBCPKCS7Decrypt(key: key, iv: iv, data: Data(bytes(vector.emptyCiphertextHex)))
            XCTAssertEqual(emptyPlain, Data(), "整块 0x10 填充应被完整去除")
        }

        let key128 = Data(bytes("000102030405060708090a0b0c0d0e0f"))
        let invalidPadding: [(name: String, ciphertextHex: String)] = [
            ("pad=0x00", "0a940bb5416ef045f1c39458c653ea5a"),
            ("pad=0x11 超过 16", "61bf38dd9e32c5628c42a18af5339995"),
            ("pad=15 但存在不一致填充字节", "c6a13b37878f5b826f4f8162a1c8d879"),
            ("pad=2 但前一字节不是 0x02", "d0808cd7270f5856d3a8e4bf5deb0421"),
        ]
        for item in invalidPadding {
            XCTAssertThrowsError(try OpenSSHBcrypt.aesCBCPKCS7Decrypt(key: key128, iv: iv, data: Data(bytes(item.ciphertextHex))),
                                 "非法 PKCS#7 填充（\(item.name)）必须报错") { error in
                guard case SSHError.keyLoadFailed(let message) = error else {
                    XCTFail("\(item.name) 应抛 keyLoadFailed，实际: \(error)")
                    return
                }
                XCTAssertTrue(message.contains("口令") && message.contains("PKCS#7"),
                              "\(item.name) 错误应明确指向口令/PKCS#7，实际: \(message)")
                XCTAssertFalse(message.contains("暂不支持") || message.contains("未实现"),
                               "错误口令/非法填充不应被误判为算法未实现: \(message)")
            }
        }
        let validCiphertext = Data(bytes("07feef74e1d5036e900eee118e949293"))
        XCTAssertThrowsError(try OpenSSHBcrypt.aesCBCPKCS7Decrypt(key: key128, iv: iv, data: Data()), "空密文不合法")
        XCTAssertThrowsError(try OpenSSHBcrypt.aesCBCPKCS7Decrypt(key: key128, iv: iv, data: Data(repeating: 0, count: 15)),
                             "CBC 密文不是整块应报错")
        XCTAssertThrowsError(try OpenSSHBcrypt.aesCBCPKCS7Decrypt(key: key128, iv: iv, data: Data(repeating: 0, count: 17)))
        XCTAssertThrowsError(try OpenSSHBcrypt.aesCBCPKCS7Decrypt(key: Data(repeating: 0, count: 20), iv: iv, data: validCiphertext))
        XCTAssertThrowsError(try OpenSSHBcrypt.aesCBCPKCS7Decrypt(key: key128, iv: Data(repeating: 0, count: 15), data: validCiphertext))
    }

    // MARK: - 加密私钥解析

    func testBcryptEncryptedEd25519ECDSARSAKeysDecryptAndMatchPlaintext() throws {
        // Ed25519：口令含非 ASCII 字符，验证 UTF-8 口令字节；明文对照件由同一加密私钥去口令得到。
        let edPass = "ed-口令-Passphrase-42"
        let edEncryptedURL = try generateKey(name: "ed_enc", type: "ed25519", passphrase: edPass)
        let edPlainURL = try plaintextCopy(of: edEncryptedURL, passphrase: edPass, name: "ed_plain")
        let edPlain = try OpenSSHKey.parse(path: edPlainURL.path)
        let edEncrypted = try OpenSSHKey.parse(path: edEncryptedURL.path, passphrase: edPass)
        XCTAssertEqual(try headerCipher(ofPrivateKeyURL: edEncryptedURL), "aes256-ctr", "默认 bcrypt cipher 应保持 aes256-ctr")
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

    func testNewBcryptCiphersDecryptEd25519AndRSAMatchPlaintext() throws {
        let passphrase = "new-cipher-passphrase-口令"
        let ciphers = ["aes128-ctr", "aes192-ctr", "aes128-cbc", "aes192-cbc", "aes256-cbc"]
        for (index, cipher) in ciphers.enumerated() {
            // Ed25519：解密后公钥与同一私钥去口令得到的明文件一致。
            let edURL = try generateKey(name: "ed_new_\(index)", type: "ed25519", passphrase: passphrase, cipher: cipher)
            XCTAssertEqual(try headerCipher(ofPrivateKeyURL: edURL), cipher, "ssh-keygen 应实际使用 \(cipher)")
            let edPlainURL = try plaintextCopy(of: edURL, passphrase: passphrase, name: "ed_new_phys_\(index)")
            let edPlain = try OpenSSHKey.parse(path: edPlainURL.path)
            let edEncrypted = try OpenSSHKey.parse(path: edURL.path, passphrase: passphrase)
            XCTAssertEqual(edEncrypted.algorithm, .ed25519)
            guard let edPlainKey = edPlain.privateKey, let edEncryptedKey = edEncrypted.privateKey else {
                XCTFail("\(cipher) Ed25519 应解出可用私钥")
                continue
            }
            XCTAssertEqual(edEncryptedKey.publicKey, edPlainKey.publicKey, "\(cipher) Ed25519 解密后公钥应与明文一致")
            let edFields = try publicKeyFields(of: edURL)
            XCTAssertEqual(String(openSSHPublicKey: edEncryptedKey.publicKey), "\(edFields.type) \(edFields.base64)")
            XCTAssertEqual(try OpenSSHKey.load(path: edURL.path, passphrase: passphrase).publicKey, edPlainKey.publicKey)

            // RSA：解密后的公钥 blob 与 PKCS#1 v1.5 确定性签名（SHA-512/SHA-256/SHA-1）逐字节对照明文私钥。
            let rsaURL = try generateKey(name: "rsa_new_\(index)", type: "rsa", passphrase: passphrase, bits: 2048, cipher: cipher)
            XCTAssertEqual(try headerCipher(ofPrivateKeyURL: rsaURL), cipher, "ssh-keygen 应实际使用 \(cipher)")
            let rsaPlainURL = try plaintextCopy(of: rsaURL, passphrase: passphrase, name: "rsa_new_phys_\(index)")
            let rsaPlain = try OpenSSHKey.parse(path: rsaPlainURL.path)
            let rsaEncrypted = try OpenSSHKey.parse(path: rsaURL.path, passphrase: passphrase)
            XCTAssertEqual(rsaEncrypted.algorithm, .rsa)
            XCTAssertNil(rsaEncrypted.privateKey)
            guard let plainRSA = rsaPlain.rsaKey, let encryptedRSA = rsaEncrypted.rsaKey else {
                XCTFail("\(cipher) RSA 应解出自定义 RSA 私钥")
                continue
            }
            XCTAssertEqual(encryptedRSA.publicKeyBlob, plainRSA.publicKeyBlob, "\(cipher) RSA 解密后公钥 blob 应与明文一致")
            XCTAssertEqual(encryptedRSA.keySizeBits, 2048)
            let payload = Data("MacXterm pure Swift bcrypt \(cipher) RSA payload".utf8)
            for algorithm in ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"] {
                XCTAssertEqual(try encryptedRSA.signature(for: payload, algorithm: algorithm),
                               try plainRSA.signature(for: payload, algorithm: algorithm),
                               "\(cipher) RSA \(algorithm) 签名应与明文私钥一致")
            }
        }
    }

    func testNewBcryptCiphersWrongOrMissingPassphraseReportsClearErrorWithoutFallback() throws {
        let passphrase = "correct-new-cipher-口令"
        let ciphers = ["aes128-ctr", "aes192-ctr", "aes128-cbc", "aes192-cbc", "aes256-cbc"]
        for (index, cipher) in ciphers.enumerated() {
            for (kind, type, bits) in [("ed", "ed25519", nil as Int?), ("rsa", "rsa", 2048 as Int?)] {
                let url = try generateKey(name: "wrong_\(kind)_\(index)", type: type, passphrase: passphrase,
                                          bits: bits, cipher: cipher)
                XCTAssertEqual(try headerCipher(ofPrivateKeyURL: url), cipher)
                assertKeyLoadFailed(try OpenSSHKey.parse(path: url.path, passphrase: "definitely-wrong")) { message in
                    XCTAssertTrue(message.contains("口令") && (message.contains("错误") || message.contains("不正确")),
                                  "\(cipher) \(kind) 错误口令应明确提示，实际: \(message)")
                    XCTAssertFalse(message.contains("暂不支持") || message.contains("未实现"),
                                   "\(cipher) 错误口令不应被误判为未实现能力: \(message)")
                }
                for missing in [nil, ""] as [String?] {
                    assertKeyLoadFailed(try OpenSSHKey.parse(path: url.path, passphrase: missing)) { message in
                        XCTAssertTrue(message.contains("需要提供口令"), "\(cipher) \(kind) 缺少口令应明确提示，实际: \(message)")
                    }
                    XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: url.path, passphrase: missing)),
                                 "\(cipher) 缺失口令不得回退系统 ssh")
                }
                // 已支持的 cipher：正确或错误口令均由纯 Swift 处理，绝不回退系统 ssh。
                XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: url.path, passphrase: "definitely-wrong")),
                             "\(cipher) 错误口令不得回退系统 ssh")
                XCTAssertFalse(SystemSSHSupport.requiresSystemSSH(.privateKey(path: url.path, passphrase: "definitely-wrong")))
                XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: url.path, passphrase: passphrase)),
                             "\(cipher) 已由纯 Swift 支持，不应回退系统 ssh")
            }
        }
    }

    func testUnsupportedBcryptCipherKeepsSystemFallback() throws {
        let passphrase = "legacy-passphrase"
        // 本机 OpenSSH 10.5p1 的 ssh-keygen -Z 可生成 chacha20-poly1305@openssh.com；纯 Swift 仍未实现该 AEAD cipher，
        // 因此继续由系统 ssh + askpass 回退，同时 aes*-cbc/ctr 已不再走回退。
        let legacyCipher = "chacha20-poly1305@openssh.com"
        let url = try generateKey(name: "legacy_ed", type: "ed25519", passphrase: passphrase, cipher: legacyCipher)
        XCTAssertEqual(try headerCipher(ofPrivateKeyURL: url), legacyCipher)
        assertKeyLoadFailed(try OpenSSHKey.parse(path: url.path, passphrase: passphrase)) { message in
            XCTAssertTrue(message.contains("暂不支持") && message.contains("bcrypt") && message.contains(legacyCipher),
                          "尚未支持的 bcrypt cipher 应明确报告暂不支持并保留回退，实际: \(message)")
            XCTAssertTrue(message.contains("aes128-cbc") && message.contains("aes256-cbc") && message.contains("aes128-ctr"),
                          "错误信息应列出当前已支持的 cipher，实际: \(message)")
        }
        let method = SSHAuthMethod.privateKey(path: url.path, passphrase: passphrase)
        XCTAssertEqual(SystemSSHSupport.systemSSHAuthentication(for: method),
                       .encryptedPrivateKey(path: url.path, passphrase: passphrase))
        XCTAssertTrue(SystemSSHSupport.requiresSystemSSH(method))
        XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: url.path, passphrase: nil)))
        XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: url.path, passphrase: "")))

        // 新近支持的 CBC cipher 不再回退；其错误口令仍直接报错。
        for (index, cipher) in ["aes128-cbc", "aes256-cbc"].enumerated() {
            let supported = try generateKey(name: "supported_cbc_\(index)", type: "ed25519", passphrase: passphrase, cipher: cipher)
            XCTAssertEqual(try headerCipher(ofPrivateKeyURL: supported), cipher)
            XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: supported.path, passphrase: passphrase)),
                         "\(cipher) 已由纯 Swift 支持，不应回退系统 ssh")
            XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: supported.path, passphrase: "wrong-password")),
                         "\(cipher) 错误口令应直接报错而不回退")
        }
    }
}
