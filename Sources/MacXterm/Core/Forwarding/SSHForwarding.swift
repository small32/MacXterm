import Foundation
import Darwin

public enum SSHForwardingError: Error, Equatable {
    case invalidEndpoint
    case unsupportedAuthentication
    case invalidIdentityPath
}

public enum SSHForward: Equatable {
    case local(listen: UInt16, host: String, port: UInt16)
    case remote(listen: UInt16, host: String, port: UInt16)
    case dynamic(listen: UInt16)

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-") && name.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    private static func checkedHost(_ host: String, bracketIPv6: Bool) throws -> String {
        if validName(host) { return host }
        var address = in6_addr()
        guard !host.utf8.contains(0), inet_pton(AF_INET6, host, &address) == 1 else {
            throw SSHForwardingError.invalidEndpoint
        }
        return bracketIPv6 ? "[\(host)]" : host
    }

    func arguments(for config: SSHConfig) throws -> [String] {
        guard config.port > 0, Self.validName(config.user),
              config.timeout > 0, config.timeout <= Double(Int32.max) else {
            throw SSHForwardingError.invalidEndpoint
        }
        let server = try Self.checkedHost(config.host, bracketIPv6: false)
        var args = ["-F", "/dev/null", "-N", "-T", "-n", "-a", "-x",
                    "-o", "BatchMode=yes", "-o", "PreferredAuthentications=publickey",
                    "-o", "StrictHostKeyChecking=yes", "-o", "UpdateHostKeys=no",
                    "-o", "ExitOnForwardFailure=yes", "-o", "GatewayPorts=no",
                    "-o", "ConnectTimeout=\(Int(config.timeout.rounded(.up)))",
                    "-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3",
                    "-p", String(config.port), "-l", config.user]
        switch config.authMethod {
        case .custom: break
        case .privateKey(let path, nil):
            guard path.hasPrefix("/"), !path.contains("%"), !path.contains("${"),
                  path.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw SSHForwardingError.invalidIdentityPath
            }
            args += ["-o", "IdentitiesOnly=yes", "-i", path]
        default: throw SSHForwardingError.unsupportedAuthentication
        }
        switch self {
        case .dynamic(let listen):
            guard listen > 0 else { throw SSHForwardingError.invalidEndpoint }
            args += ["-D", "127.0.0.1:\(listen)"]
        case .local(let listen, let host, let port), .remote(let listen, let host, let port):
            guard listen > 0, port > 0 else { throw SSHForwardingError.invalidEndpoint }
            let target = try Self.checkedHost(host, bracketIPv6: true)
            let flag: String
            if case .local = self { flag = "-L" } else { flag = "-R" }
            args += [flag, "127.0.0.1:\(listen):\(target):\(port)"]
        }
        return args + ["--", server]
    }
}

public final class SSHForwardingSession {
    private let process: Process

    public convenience init(config: SSHConfig, forward: SSHForward) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = try forward.arguments(for: config)
        process.environment = ProcessInfo.processInfo.environment.filter { $0.key == "SSH_AUTH_SOCK" }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try self.init(process: process)
    }

    init(process: Process) throws {
        self.process = process
        try process.run()
    }

    // Process liveness does not imply the server accepted the forward.
    public var isRunning: Bool { process.isRunning }
    public var exitStatus: Int32? { process.isRunning ? nil : process.terminationStatus }

    public func stop() {
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }
}
