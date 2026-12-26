import Foundation
import XCTest
@testable import MacXterm

final class ForwardingTests: XCTestCase {
    private let config = SSHConfig(host: "127.0.0.1", port: 2222, user: "test")
    private let socks = SSHForward.dynamic(listen: 1080)

    func testLoopbackBindings() throws {
        let local = SSHForward.local(listen: 8080, host: "localhost", port: 80)
        let remote = SSHForward.remote(listen: 9000, host: "::1", port: 443)
        for (rule, flag, spec) in [(local, "-L", "127.0.0.1:8080:localhost:80"),
                                   (remote, "-R", "127.0.0.1:9000:[::1]:443"),
                                   (socks, "-D", "127.0.0.1:1080")] {
            let args = try rule.arguments(for: config)
            XCTAssertEqual(Array(args.suffix(4)), [flag, spec, "--", config.host])
            for option in ["StrictHostKeyChecking=yes", "BatchMode=yes", "GatewayPorts=no",
                           "ExitOnForwardFailure=yes", "PreferredAuthentications=publickey"] {
                XCTAssertTrue(args.contains(option))
            }
        }
    }

    func testInvalidEndpoints() {
        for host in ["-oProxyCommand=x", "a:80", "a\n", "::1\0x", "user@localhost", "/tmp/socket"] {
            XCTAssertThrowsError(try socks.arguments(for: SSHConfig(host: host, user: "test")))
            XCTAssertThrowsError(try SSHForward.local(listen: 1, host: host, port: 80).arguments(for: config))
        }
        XCTAssertThrowsError(try SSHForward.dynamic(listen: 0).arguments(for: config))
        XCTAssertThrowsError(try SSHForward.remote(listen: 1, host: "localhost", port: 0).arguments(for: config))
    }

    func testAuthentication() throws {
        var server = config
        server.authMethod = .password("secret")
        XCTAssertThrowsError(try socks.arguments(for: server))
        server.authMethod = .privateKey(path: "/tmp/key", passphrase: "secret")
        XCTAssertThrowsError(try socks.arguments(for: server))
        server.authMethod = .privateKey(path: "/tmp/key file", passphrase: nil)
        let args = try socks.arguments(for: server)
        XCTAssertTrue(args.contains("/tmp/key file"))
        XCTAssertTrue(args.contains("IdentitiesOnly=yes"))
    }

    func testStopAndRelease() throws {
        for explicitStop in [true, false] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["5"]
            var session: SSHForwardingSession? = try SSHForwardingSession(process: process)
            XCTAssertTrue(session?.isRunning == true)
            if explicitStop { session?.stop() } else { session = nil }
            process.waitUntilExit()
            XCTAssertEqual(process.terminationReason, .uncaughtSignal)
            if explicitStop {
                XCTAssertEqual(session?.exitStatus, process.terminationStatus)
                session?.stop()
            }
        }
    }
}
