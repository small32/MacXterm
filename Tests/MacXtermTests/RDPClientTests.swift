import Darwin
import Foundation
import XCTest
@testable import MacXterm

final class RDPClientTests: XCTestCase {
    private func desktop(_ host: String = "10.0.0.1", user: String = "user") throws -> DesktopEndpoint {
        try DesktopEndpoint(bookmark: BookmarkRecord(typeCode: 91, fields: ["4", host, "", user], tailGroups: []))
    }

    func testNLAAndCertificatePolicy() throws {
        let args = try RDPClient.arguments(for: desktop("::1", user: "DOMAIN\\user"))
        XCTAssertEqual(args, ["/v:[::1]:3389", "/u:DOMAIN\\user", "/sec:nla", "/cert:deny", "/from-stdin:force"])
        for host in ["-option", "a:3389", "a b", "a/b", "a\nb", "user@localhost", ".", ".."] {
            XCTAssertThrowsError(try RDPClient.arguments(for: desktop(host)))
        }
        for user in ["", "  ", "user\r\n", "user\0"] {
            XCTAssertThrowsError(try RDPClient.arguments(for: desktop(user: user)))
        }
    }

    func testCertificatePolicyArgumentVariant() throws {
        let strict = try RDPClient.arguments(for: desktop(), certificate: .deny)
        XCTAssertEqual(strict, ["/v:10.0.0.1:3389", "/u:user", "/sec:nla", "/cert:deny", "/from-stdin:force"])
        // 用户接受的例外：deny 打底并绑定指纹（单个组合参数，无冒号小写 hex），不再使用 /cert:ignore。
        let hex = (0..<32).map { String(format: "%02x", $0) }.joined()
        let bound = try RDPClient.arguments(for: desktop(), certificate: .fingerprint(hex))
        XCTAssertEqual(bound, ["/v:10.0.0.1:3389", "/u:user", "/sec:nla",
                               "/cert:deny,fingerprint:sha256:\(hex)", "/from-stdin:force"])
        // 冒号分隔、大写形式归一为同一参数。
        let colonized = (0..<32).map { String(format: "%02X", $0) }.joined(separator: ":")
        XCTAssertEqual(try RDPClient.arguments(for: desktop(), certificate: .fingerprint(colonized)), bound)
    }

    func testRejectBeforeAskingForPassword() throws {
        let missing: () throws -> String = { XCTFail("不可用时不应读取钥匙串"); return "" }
        XCTAssertThrowsError(try RDPClient(endpoint: desktop(), executable: nil, password: missing)) {
            XCTAssertEqual($0 as? RDPError, .missingClient)
        }
        let vnc = try DesktopEndpoint(bookmark: BookmarkRecord.decode("#128#5%10.0.0.1%5900").get())
        XCTAssertThrowsError(try RDPClient(endpoint: vnc, executable: nil, password: missing)) {
            XCTAssertEqual($0 as? DesktopError, .unsupportedProtocol)
        }
        for invalid in ["", "one\ntwo", "one\0two", String(repeating: "a", count: 512)] {
            XCTAssertThrowsError(try RDPClient(endpoint: desktop(), executable: URL(fileURLWithPath: "/usr/bin/false")) { invalid }) {
                XCTAssertEqual($0 as? RDPError, .invalidPassword)
            }
        }
    }

    func testSessionLaunchUsesExactPathAndPrivateStdin() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let client = root.appendingPathComponent("test client")
        let fixture = #"""
        #!/bin/sh
        [ "$#" -eq 5 ] && [ "$1" = '/v:10.0.0.1:3390' ] && [ "$2" = '/u:user' ] || exit 2
        IFS= read -r line || exit 3
        [ "$line" = 'test value' ] || exit 4
        if IFS= read -r extra; then exit 5; fi
        exit 0
        """#
        try fixture.write(to: client, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: client.path)
        let creds = MemoryCredentialStore()
        var service = SessionService()
        for group in ["a", "b"] {
            let path = SessionPath([group, "demo"])
            service.store.add(Session(path: path, name: "demo", kind: .rdp,
                                      conn: ConnectionParams(host: "10.0.0.1", port: 3390, user: "user")))
            try creds.setSecret(group == "a" ? "other" : "test value", kind: .password, forSession: path.key)
        }
        XCTAssertThrowsError(try service.startRDP(for: SessionPath(["demo"]), credentials: creds, executable: client))
        let path = SessionPath(["b", "demo"])
        XCTAssertThrowsError(try service.startRDP(for: path, credentials: MemoryCredentialStore(), executable: client))
        let session = try service.startRDP(for: path, credentials: creds, executable: client)
        let deadline = ContinuousClock.now + .seconds(3)
        while session.isRunning && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(session.exitStatus, 0)
        session.stop()
    }

    func testImportedEndpointsAfterRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sessions.ini")
        let tsv = root.appendingPathComponent("sessions.tsv")
        let ini = "[Bookmarks]\r\nDesktop=#91#4%10.0.0.1%3391%user\r\nView=#128#5%10.0.0.1%%-1\r\n"
        try ini.write(to: file, atomically: true, encoding: .utf8)
        var first = SessionService()
        XCTAssertEqual(try first.importINI(path: file), 2)
        try first.store.save(to: tsv)
        let restored = try SessionService(store: SessionStore.load(from: tsv).get().0)
        let rdp = try restored.desktopEndpoint(for: SessionPath(["Bookmarks", "Desktop"]))
        XCTAssertEqual(try RDPClient.arguments(for: rdp).first, "/v:10.0.0.1:3391")
        XCTAssertEqual(rdp.username, "user")
        let vnc = try restored.desktopEndpoint(for: SessionPath(["Bookmarks", "View"]))
        XCTAssertEqual(vnc.port, 5900)
        XCTAssertNil(vnc.username)
    }

    func testDesktopDefaultsAndMalformedImportedPort() throws {
        var service = SessionService()
        var session = Session(name: "demo", kind: .rdp, host: "10.0.0.1", port: 0)
        service.store.add(session)
        XCTAssertEqual(try service.desktopEndpoint(for: session.path).port, 3389)
        session.kind = .vnc
        service.store.add(session)
        XCTAssertEqual(try service.desktopEndpoint(for: session.path).port, 5900)
        let client = try service.secureVNC(for: session.path, credentials: MemoryCredentialStore())
        client.close()
        session.options["moba.bookmark"] = "#128#5%10.0.0.1%70000"
        service.store.add(session)
        XCTAssertThrowsError(try service.desktopEndpoint(for: session.path))
    }

    @MainActor
    func testUnencryptedPortRejectsTLSAndStopWakesBlockedReader() async throws {
        let path = "/Bookmarks/value"
        let vnc = SessionPath([path])
        var service = SessionService()
        service.store.add(Session(path: vnc, name: "Demo", kind: .vnc, conn: ConnectionParams(host: "10.0.0.1", port: 5900)))
        let noPassword = MemoryCredentialStore()
        let noClient = try service.secureVNC(for: vnc, credentials: noPassword)
        defer { noClient.close() }
        let creds = MemoryCredentialStore()
        try creds.setSecret("test", kind: .password, forSession: vnc.key)
        let client = try service.secureVNC(for: vnc, credentials: creds)
        client.close()
        let rdp = SessionPath([path])
        var other = SessionService()
        other.store.add(Session(path: rdp, name: "Demo", kind: .rdp, conn: ConnectionParams(host: "10.0.0.1", port: 3389, user: "user")))
        XCTAssertThrowsError(try other.startRDP(for: rdp, credentials: noPassword, executable: nil)) {
            XCTAssertEqual($0 as? RDPError, .missingClient)
        }
    }

    func testBundledClientLookupInAppBundle() throws {
        let dir = NSTemporaryDirectory() + "MacXtermBundle-" + UUID().uuidString
        let app = URL(fileURLWithPath: dir).appendingPathComponent("MacXterm.app")
        let bin = app.appendingPathComponent("Contents/Resources/FreeRDP/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        XCTAssertNil(RDPClient.bundledClient(in: app))
        let client = bin.appendingPathComponent("sdl-freerdp")
        try Data([0x7f, 0x45, 0x4c, 0x46]).write(to: client)
        XCTAssertNil(RDPClient.bundledClient(in: app))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: client.path)
        XCTAssertEqual(RDPClient.bundledClient(in: app), client)
        let flatApp = URL(fileURLWithPath: dir).appendingPathComponent("Flat.app")
        let flat = flatApp.appendingPathComponent("Resources/FreeRDP/bin")
        try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
        let flatClient = flat.appendingPathComponent("sdl-freerdp")
        try Data([0x7f, 0x45, 0x4c, 0x46]).write(to: flatClient)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: flatClient.path)
        XCTAssertEqual(RDPClient.bundledClient(in: flatApp), flatClient)
    }
}
