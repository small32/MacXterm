import XCTest
import Crypto
import NIOSSH
@testable import MacXterm

final class OpenSSHKeyTests: XCTestCase {
    /// 最小 openssh-key-v1 负载构造器（测试专用）。
    private struct Writer {
        var data = Data()
        mutating func u32(_ v: UInt32) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
        }
        mutating func string(_ d: Data) {
            u32(UInt32(d.count))
            data.append(d)
        }
        mutating func string(_ s: String) { string(Data(s.utf8)) }
    }

    private func makeEd25519PrivateKeyText() -> (text: String, publicKey: NIOSSHPublicKey) {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation
        let priv64 = key.rawRepresentation + pub

        var pubBlob = Writer()
        pubBlob.string("ssh-ed25519")
        pubBlob.string(pub)
        var privBlob = Writer()
        privBlob.u32(0x12345678)
        privBlob.u32(0x12345678)
        privBlob.string("ssh-ed25519")
        privBlob.string(pub)
        privBlob.string(priv64)
        privBlob.string("test@example")

        var w = Writer()
        w.string("none")
        w.string("none")
        w.string("")
        w.u32(1)
        w.string(pubBlob.data)
        w.string(privBlob.data)

        var payload = Data("openssh-key-v1\u{0}".utf8)
        payload.append(w.data)
        let b64 = payload.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        let text = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(b64)\n-----END OPENSSH PRIVATE KEY-----\n"
        let expected = try! NIOSSHPublicKey(openSSHPublicKey: "ssh-ed25519 " + pubBlob.data.base64EncodedString())
        return (text, expected)
    }

    func testLoadGeneratedEd25519Key() throws {
        let (text, expectedPublicKey) = makeEd25519PrivateKeyText()
        let key = try OpenSSHKey.load(text: text)
        XCTAssertEqual(key.publicKey, expectedPublicKey)
    }

    func testRejectsNonOpenSSHFormat() {
        let pem = "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n"
        XCTAssertThrowsError(try OpenSSHKey.load(text: pem)) { error in
            guard case SSHError.unsupported = error else {
                return XCTFail("应报 unsupported，实际: \(error)")
            }
        }
    }

    func testRejectsGarbageBase64() {
        let text = "-----BEGIN OPENSSH PRIVATE KEY-----\nnot-base64!!\n-----END OPENSSH PRIVATE KEY-----\n"
        XCTAssertThrowsError(try OpenSSHKey.load(text: text)) { error in
            guard case SSHError.keyLoadFailed = error else {
                return XCTFail("应报 keyLoadFailed，实际: \(error)")
            }
        }
    }

    func testMissingFileFails() {
        XCTAssertThrowsError(try OpenSSHKey.load(path: "/tmp/mx-no-such-key-file")) { error in
            guard case SSHError.keyLoadFailed = error else {
                return XCTFail("应报 keyLoadFailed，实际: \(error)")
            }
        }
    }

    func testWrongCheckIntRejected() throws {
        // 把私钥段 check1/check2 改坏：构造一个校验不一致的负载。
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation
        var privBlob = Writer()
        privBlob.u32(1)
        privBlob.u32(2) // 与上一个不一致
        privBlob.string("ssh-ed25519")
        privBlob.string(pub)
        privBlob.string(key.rawRepresentation + pub)
        privBlob.string("")
        var w = Writer()
        w.string("none")
        w.string("none")
        w.string("")
        w.u32(1)
        w.string(pub)
        w.string(privBlob.data)
        var payload = Data("openssh-key-v1\u{0}".utf8)
        payload.append(w.data)
        let text = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(payload.base64EncodedString())\n-----END OPENSSH PRIVATE KEY-----\n"
        XCTAssertThrowsError(try OpenSSHKey.load(text: text)) { error in
            guard case SSHError.keyLoadFailed = error else {
                return XCTFail("应报 keyLoadFailed，实际: \(error)")
            }
        }
    }
}


final class OpenSSHEncryptedCipherCrossCheckTests: XCTestCase {
    func testSSKeygenGenerated3DESAndAESGCMKeysParseWithPureSwift() throws {
        let keygen = "/usr/bin/ssh-keygen"
        guard FileManager.default.isExecutableFile(atPath: keygen) else {
            throw XCTSkip("需要 ssh-keygen 生成临时测试密钥")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mx-cipher-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let passphrase = "mx-test-pass"
        for cipher in ["3des-cbc", "aes128-gcm@openssh.com", "aes256-gcm@openssh.com"] {
            let path = root.appendingPathComponent("id_\(cipher.replacingOccurrences(of: "@", with: "_"))").path
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: keygen)
            proc.arguments = ["-q", "-t", "ed25519", "-N", passphrase, "-Z", cipher, "-f", path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, 0, "ssh-keygen -Z \(cipher) 失败")
            XCTAssertNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: path, passphrase: passphrase)),
                         "\(cipher) 应走纯 Swift 解密，不应回退系统 ssh")
            let parsed = try OpenSSHKey.parse(path: path, passphrase: passphrase)
            XCTAssertNotNil(parsed.privateKey, "\(cipher) 应解析出 Ed25519 私钥")
            XCTAssertThrowsError(try OpenSSHKey.parse(path: path, passphrase: "wrong-pass"),
                                 "\(cipher) 错误口令必须失败")
        }
        // chacha20-poly1305@openssh.com 仍应明确回退系统 ssh
        let chachaPath = root.appendingPathComponent("id_chacha").path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: keygen)
        proc.arguments = ["-q", "-t", "ed25519", "-N", passphrase, "-Z", "chacha20-poly1305@openssh.com", "-f", chachaPath]
        try proc.run(); proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        XCTAssertNotNil(SystemSSHSupport.systemSSHAuthentication(for: .privateKey(path: chachaPath, passphrase: passphrase)))
    }
}
