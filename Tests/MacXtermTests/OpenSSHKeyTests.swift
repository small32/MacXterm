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
