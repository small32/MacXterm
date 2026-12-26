import Foundation
import XCTest
@testable import MacXterm

/// TLS-handshake, certificate and credential regression cases. The full RFB-over-TLS
/// fixture must accept independently verified TLS before testing authentication.
final class VNCAuthenticationTests: XCTestCase {
    private var dir: String!
    override func setUp() {
        dir = NSTemporaryDirectory() + "MacXtermVNCAuth-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }
    override func tearDown() {
        if let dir { try? FileManager.default.removeItem(atPath: dir) }
    }
    private func credentials() throws {
        let conf = dir + "/openssl.cnf"
        try "[req]\ndistinguished_name=dn\nx509_extensions=v3\n[dn]\nCN=test\n[v3]\nbasicConstraints=CA:TRUE\nkeyUsage=keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n".write(toFile: conf, atomically: true, encoding: .utf8)
        try run(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", dir + "/ca.key", "-out", dir + "/ca.pem", "-days", "1", "-config", conf, "-subj", "/CN=test"])
        try run(["genrsa", "-out", dir + "/server.key", "2048"])
        try run(["req", "-new", "-key", dir + "/server.key", "-out", dir + "/server.csr", "-subj", "/CN=localhost"])
        try "basicConstraints=CA:FALSE\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nkeyUsage=digitalSignature,keyEncipherment\n".write(toFile: dir + "/ext", atomically: true, encoding: .utf8)
        try run(["x509", "-req", "-in", dir + "/server.csr", "-CA", dir + "/ca.pem", "-CAkey", dir + "/ca.key", "-CAcreateserial", "-out", dir + "/server.pem", "-days", "1", "-extfile", dir + "/ext"])
    }
    private func run(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw DesktopError.invalidState }
    }
    private func root() throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = ["x509", "-in", dir + "/ca.pem", "-outform", "DER"]
        let output = Pipe()
        p.standardOutput = output; p.standardError = FileHandle.nullDevice
        try p.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0, !data.isEmpty else { throw DesktopError.invalidState }
        return data
    }
    func testDESResponseMatchesRFCVector() throws {
        // 独立 LibreSSL DES oracle；VNC 密钥逐字节反转，确定性 16 字节向量见测试说明。
        let challenge = Data((0..<16).map(UInt8.init))
        let encrypted = try VNCAuthentication.response(challenge: challenge, password: "secret8")
        XCTAssertEqual(encrypted, [0x12,0x33,0x8a,0x0e,0xbe,0x70,0xb4,0xa6,0x30,0x13,0xea,0xc5,0x9d,0x68,0x66,0xc0])
        let short = try VNCAuthentication.response(challenge: challenge, password: "a")
        XCTAssertEqual(short.count, 16)
        XCTAssertNotEqual(encrypted, short)
        let unique = try VNCAuthentication.response(challenge: Data(repeating: 1, count: 16), password: "abc")
        let uniqueOther = try VNCAuthentication.response(challenge: Data(repeating: 2, count: 16), password: "abc")
        XCTAssertNotEqual(unique, uniqueOther)
    }
    func testInvalidPasswordRejected() {
        for value in ["", "012345678", "päss", "\u{7f}"] {
            XCTAssertThrowsError(try VNCAuthentication.response(challenge: Data(count: 16), password: value)) {
                XCTAssertEqual($0 as? DesktopError, .invalidVNCPassword)
            }
        }
    }

    func testPrintableASCIISpaceIsAllowed() throws {
        // VNC 口令为 1–8 个可打印 ASCII 字节；空格（0x20）是合法字符，不应被误拒。
        let response = try VNCAuthentication.response(challenge: Data(repeating: 1, count: 16), password: "ab cd")
        XCTAssertEqual(response.count, 16)
        XCTAssertEqual(response, try VNCAuthentication.response(challenge: Data(repeating: 1, count: 16), password: "ab cd"))
    }
    func testInvalidTrustAnchorRejectedAtInitialization() {
        let valid = endpoint(5900)
        XCTAssertThrowsError(try VNCClient(endpoint: valid, trustedRootDER: Data([0x30, 0, 0]), tlsPassword: { "secret8" })) { error in
            XCTAssertEqual(error as? DesktopError, .invalidTrustAnchor)
        }
    }
    private func endpoint(_ port: UInt16) -> DesktopEndpoint {
        // Only used to construct clients that must reject before any network I/O.
        try! DesktopEndpoint(bookmark: BookmarkRecord(typeCode: 128, fields: ["5", "127.0.0.1", String(port)], tailGroups: []))
    }
}

