import XCTest
@testable import MacXterm

final class SSHConfigTests: XCTestCase {
    func testDefaults() {
        let config = SSHConfig(host: "10.0.0.1", user: "root")
        XCTAssertEqual(config.port, 22)
        XCTAssertEqual(config.timeout, 15)
        XCTAssertEqual(config.terminalType, "xterm-256color")
        XCTAssertEqual(config.authMethod, .custom)
        XCTAssertTrue(config.isComplete)
    }

    func testIncompleteConfig() {
        XCTAssertFalse(SSHConfig(host: "", user: "root").isComplete)
        XCTAssertFalse(SSHConfig(host: "10.0.0.1", user: "").isComplete)
        XCTAssertFalse(SSHConfig(host: "10.0.0.1", port: 0, user: "root").isComplete)
    }

    func testFromConnectionParams() {
        let conn = ConnectionParams(host: "10.0.0.1", port: 2222, user: "user")
        let config = SSHConfig(from: conn, authMethod: .password("secret"))
        XCTAssertEqual(config?.host, "10.0.0.1")
        XCTAssertEqual(config?.port, 2222)
        XCTAssertEqual(config?.user, "user")
        XCTAssertEqual(config?.authMethod, .password("secret"))
    }

    func testFromConnectionParamsDefaultsPort() {
        let conn = ConnectionParams(host: "10.0.0.1", port: 0, user: "user")
        XCTAssertEqual(SSHConfig(from: conn, authMethod: .custom)?.port, 22)
    }

    func testFromConnectionParamsRejectsEmptyHost() {
        let conn = ConnectionParams(host: "", port: 22, user: "user")
        XCTAssertNil(SSHConfig(from: conn, authMethod: .custom))
    }

    func testAuthMethodEquality() {
        XCTAssertEqual(SSHAuthMethod.password("a"), .password("a"))
        XCTAssertNotEqual(SSHAuthMethod.password("a"), .password("b"))
        XCTAssertEqual(SSHAuthMethod.privateKey(path: "/tmp/id_ed25519", passphrase: nil),
                       .privateKey(path: "/tmp/id_ed25519", passphrase: nil))
        XCTAssertNotEqual(SSHAuthMethod.privateKey(path: "/tmp/a", passphrase: "p"),
                          .privateKey(path: "/tmp/a", passphrase: nil))
    }

    func testErrorDescriptions() {
        XCTAssertNotNil(SSHError.invalidConfig("x").errorDescription)
        XCTAssertNotNil(SSHError.timeout.errorDescription)
        XCTAssertNotNil(SSHError.keyLoadFailed("x").errorDescription)
    }
}
