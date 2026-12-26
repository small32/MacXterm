import Foundation
import Darwin

public enum RDPError: Error, Equatable {
    case missingClient, invalidHost, invalidUsername, invalidPassword, inputFailed
}

/// A running FreeRDP process is not proof of a successful server login.
public final class RDPClient {
    private let process: Process

    public var isRunning: Bool { process.isRunning }
    public var exitStatus: Int32? { isRunning ? nil : process.terminationStatus }

    public static func installedClient() -> URL? {
        for bin in ["/opt/homebrew/bin", "/usr/local/bin"] {
            for name in ["sdl-freerdp3", "sdl-freerdp", "xfreerdp3", "xfreerdp"] {
                let url = URL(fileURLWithPath: bin).appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: url.path) { return url }
            }
        }
        return nil
    }

    static func arguments(for endpoint: DesktopEndpoint) throws -> [String] {
        guard endpoint.kind == .rdp else { throw DesktopError.unsupportedProtocol }
        let host = endpoint.host
        var ipv6 = in6_addr()
        let address: String
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            address = "[\(host)]"
        } else {
            guard host.utf8.count <= 253, host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
            }) else { throw RDPError.invalidHost }
            address = host
        }
        guard let user = endpoint.username, !user.trimmingCharacters(in: .whitespaces).isEmpty,
              user.rangeOfCharacter(from: .controlCharacters) == nil else { throw RDPError.invalidUsername }
        return ["/v:\(address):\(endpoint.port)", "/u:\(user)", "/sec:nla", "/cert:deny", "/from-stdin:force"]
    }

    public init(endpoint: DesktopEndpoint, executable: URL? = RDPClient.installedClient(),
                password: () throws -> String) throws {
        let arguments = try Self.arguments(for: endpoint)
        guard let executable, executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path),
              try executable.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw RDPError.missingClient }
        let value = try password()
        guard !value.isEmpty, value.utf8.count < 512, value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw RDPError.invalidPassword
        }
        let input = Pipe()
        // A single bounded line fits in the empty pipe before spawn, even if exec fails.
        do {
            try input.fileHandleForWriting.write(contentsOf: Data((value + "\n").utf8))
            try input.fileHandleForWriting.close()
        } catch { throw RDPError.inputFailed }
        process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input.fileHandleForReading
        defer { try? input.fileHandleForReading.close() }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "USER", "LANG", "TMPDIR", "DISPLAY", "XAUTHORITY", "PATH"].contains($0.key)
        }
        try process.run()
    }

    public func stop() {
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }
}
