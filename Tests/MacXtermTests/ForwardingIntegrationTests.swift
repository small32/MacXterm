import Darwin
import Foundation
import XCTest
@testable import MacXterm

final class ForwardingIntegrationTests: XCTestCase {
    private enum Failure: Error { case socket(Int32), timeout, keygen, mismatch, exited, notRejected }
    private let loopback = "127.0.0.1"

    func testLoopbackForwarding() throws {
        guard ProcessInfo.processInfo.environment["MACXTERM_TEST_SSH_FORWARDING"] == "1" else {
            throw XCTSkip("Set MACXTERM_TEST_SSH_FORWARDING=1 for local OpenSSH integration")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        func path(_ name: String) -> String { root.appendingPathComponent(name).path }
        for key in ["host", "client"] {
            let generator = Process()
            generator.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            generator.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", path(key)]
            try generator.run()
            generator.waitUntilExit()
            guard generator.terminationStatus == 0 else { throw Failure.keygen }
        }
        let target = try listener()
        defer { close(target.fd) }
        let sshPort = try unusedPort()
        let settings = """
        ListenAddress 127.0.0.1
        Port \(sshPort)
        HostKey "\(path("host"))"
        AuthorizedKeysFile "\(path("client.pub"))"
        PidFile "\(path("pid"))"
        AllowUsers \(NSUserName())
        AuthenticationMethods publickey
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        UsePAM no
        MaxSessions 0
        GatewayPorts no
        AllowTcpForwarding yes
        PermitOpen 127.0.0.1:\(target.port)
        """
        try settings.write(toFile: path("config"), atomically: true, encoding: .utf8)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        server.arguments = ["-D", "-q", "-f", path("config")]
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }
        try until {
            guard server.isRunning else { throw Failure.exited }
            return fm.fileExists(atPath: path("pid"))
        }
        let config = SSHConfig(host: loopback, port: sshPort, user: NSUserName(),
                               authMethod: .privateKey(path: path("client"), passphrase: nil), timeout: 4)
        func start(_ rule: SSHForward) throws -> SSHForwardingSession {
            let client = Process()
            client.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            client.environment = [:]
            client.standardError = FileHandle.nullDevice
            client.arguments = try ["-o", "UserKnownHostsFile=\"\(path("known_hosts"))\"",
                                    "-o", "GlobalKnownHostsFile=/dev/null", "-o", "IdentityAgent=none"]
                + rule.arguments(for: config)
            return try SSHForwardingSession(process: client)
        }
        func trust(_ key: String) throws {
            let pub = try String(contentsOfFile: path(key + ".pub"), encoding: .utf8)
            try "[127.0.0.1]:\(sshPort) \(pub)".write(toFile: path("known_hosts"), atomically: true, encoding: .utf8)
        }
        try trust("client")
        let rejected = try start(.dynamic(listen: unusedPort()))
        try until { !rejected.isRunning }
        guard rejected.exitStatus == 255 else { throw Failure.notRejected }
        try trust("host")
        for rule in [SSHForward.local(listen: try unusedPort(), host: loopback, port: target.port),
                     .remote(listen: try unusedPort(), host: loopback, port: target.port),
                     .dynamic(listen: try unusedPort())] {
            let port: UInt16
            switch rule {
            case .local(let p, _, _), .remote(let p, _, _), .dynamic(let p): port = p
            }
            let session = try start(rule)
            defer { session.stop() }
            try exchange(port, target: target, rule: rule, session: session)
            session.stop()
            try until {
                guard !session.isRunning else { return false }
                guard let fd = connectTo(port) else { return true }
                close(fd)
                return false
            }
        }
    }

    private func until(_ ready: () throws -> Bool) throws {
        let deadline = DispatchTime.now() + .seconds(6)
        while try !ready() {
            guard DispatchTime.now() < deadline else { throw Failure.timeout }
            usleep(20_000)
        }
    }

    private func address(_ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(loopback)
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    private func listener() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard fd >= 0, address(0, { bind(fd, $0, $1) }) == 0, listen(fd, 1) == 0,
              withUnsafeMutablePointer(to: &addr, { pointer in
                  pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
              }) == 0 else {
            let error = errno
            if fd >= 0 { close(fd) }
            throw Failure.socket(error)
        }
        return (fd, UInt16(bigEndian: addr.sin_port))
    }

    private func unusedPort() throws -> UInt16 {
        let socket = try listener()
        close(socket.fd)
        return socket.port
    }

    private func connectTo(_ port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        guard address(port, { connect(fd, $0, $1) }) == 0 else { close(fd); return nil }
        return fd
    }

    private func readable(_ fd: Int32) throws {
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&event, 1, 4000) > 0 else { throw Failure.timeout }
    }

    private func sendBytes(_ fd: Int32, _ bytes: [UInt8]) throws {
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, 4) == 0,
              send(fd, bytes, bytes.count, 0) == bytes.count else { throw Failure.socket(errno) }
    }

    private func receive(_ fd: Int32, _ count: Int) throws -> [UInt8] {
        var bytes = [UInt8]()
        while bytes.count < count {
            try readable(fd)
            var byte: UInt8 = 0
            guard recv(fd, &byte, 1, 0) == 1 else { throw Failure.socket(errno) }
            bytes.append(byte)
        }
        return bytes
    }

    private func exchange(_ port: UInt16, target: (fd: Int32, port: UInt16), rule: SSHForward,
                          session: SSHForwardingSession) throws {
        var connected: Int32?
        try until {
            guard session.isRunning else { throw Failure.exited }
            connected = connectTo(port)
            return connected != nil
        }
        guard let client = connected else { throw Failure.timeout }
        defer { close(client) }
        if case .dynamic = rule {
            try sendBytes(client, [5, 1, 0])
            guard try receive(client, 2) == [5, 0] else { throw Failure.mismatch }
            try sendBytes(client, [5, 1, 0, 1, 127, 0, 0, 1, UInt8(target.port >> 8), UInt8(target.port & 255)])
            guard try receive(client, 10).prefix(4) == [5, 0, 0, 1] else { throw Failure.mismatch }
        }
        let payload = Array(UUID().uuidString.utf8)
        try sendBytes(client, payload)
        try readable(target.fd)
        let peer = accept(target.fd, nil, nil)
        guard peer >= 0 else { throw Failure.socket(errno) }
        defer { close(peer) }
        guard try receive(peer, payload.count) == payload else { throw Failure.mismatch }
        let reply = Array(payload.reversed())
        try sendBytes(peer, reply)
        guard try receive(client, reply.count) == reply else { throw Failure.mismatch }
    }
}
