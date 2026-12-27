import Darwin
import Foundation

enum ZModemError: Error, LocalizedError, Equatable {
    case missingDependency(String)
    case invalidPath(URL)
    case transferFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .missingDependency(let name): return "缺少依赖：\(name)"
        case .invalidPath(let url): return "无效路径：\(url.path)"
        case .transferFailed(let status): return "lrzsz 异常退出（状态 \(status)）"
        }
    }
}

/// Requires Homebrew lrzsz and macOS sandbox-exec. Use separate workers for blocking reads and writes.
final class ZModemTransfer {
    enum Direction {
        case send(URL)
        case receive(into: URL)
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let staging: URL
    private let destination: URL?

    init(_ direction: Direction, tools: [URL] = ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: $0) }) throws {
        let fm = FileManager.default
        let name: String
        var args = ["--zmodem", "--binary", "--quiet", "--restricted", "--protect"]
        switch direction {
        case .send(let file):
            try Self.validate(file, type: .typeRegular)
            guard file.lastPathComponent != "-", !file.lastPathComponent.hasPrefix(".") else {
                throw ZModemError.invalidPath(file)
            }
            destination = nil
            name = "sz"
            args += ["--", file.lastPathComponent]
        case .receive(let directory):
            try Self.validate(directory, type: .typeDirectory)
            destination = directory.resolvingSymlinksInPath()
            name = "rz"
            args += ["--keep-uppercase"]
        }
        guard let tool = tools.map({ $0.appendingPathComponent(name).resolvingSymlinksInPath() })
            .first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
            throw ZModemError.missingDependency("lrzsz (brew install lrzsz)")
        }
        let sandbox = "/usr/bin/sandbox-exec"
        guard fm.isExecutableFile(atPath: sandbox) else { throw ZModemError.missingDependency(sandbox) }
        staging = (destination ?? fm.temporaryDirectory.resolvingSymlinksInPath())
            .appendingPathComponent(".zmodem-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            if case .send(let file) = direction {
                let copy = staging.appendingPathComponent(file.lastPathComponent)
                try fm.copyItem(at: file, to: copy)
                try Self.validate(copy, type: .typeRegular)
            }
            let profile = """
            (version 1)
            (allow default)
            (deny network* process-fork process-exec file-write*)
            (deny file-read-data (subpath "/Users") (subpath "/Volumes"))
            (allow process-exec file-read-data (literal (param "TOOL")))
            (allow file-read-data file-write* (subpath (param "STAGE")))
            """
            process.executableURL = URL(fileURLWithPath: sandbox)
            let stagePath = try Self.canonicalPath(staging)
            let toolPath = try Self.canonicalPath(tool)
            process.arguments = ["-D", "STAGE=\(stagePath)", "-D", "TOOL=\(toolPath)", "-p", profile, toolPath] + args
            process.currentDirectoryURL = staging
            process.environment = ["LC_ALL": "C"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw POSIXError(.EINVAL)
            }
            try process.run()
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    // Foundation strips /private from /private/var; sandbox filters need the kernel path.
    private static func canonicalPath(_ url: URL) throws -> String {
        guard let path = realpath(url.path, nil) else { throw ZModemError.invalidPath(url) }
        defer { free(path) }
        return String(cString: path)
    }

    private static func validate(_ url: URL, type: FileAttributeType) throws {
        guard url.isFileURL, !url.path.utf8.contains(0),
              try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == type else {
            throw ZModemError.invalidPath(url)
        }
    }

    func writeFromPeer(_ data: Data) throws {
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func readForPeer() throws -> Data? {
        var buffer = [UInt8](repeating: 0, count: 32768)
        while true {
            let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count >= 0 { return count == 0 ? nil : Data(buffer.prefix(count)) }
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    func cancel() {
        if process.isRunning { process.terminate() }
    }

    /// Call once after draining output. Only publish complete files after a successful exit.
    func finish() throws -> [URL] {
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        defer { try? FileManager.default.removeItem(at: staging) }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw ZModemError.transferFailed(process.terminationStatus)
        }
        guard let destination else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        return try files.map { file in
            try Self.validate(file, type: .typeRegular)
            guard !file.lastPathComponent.hasPrefix(".") else { throw ZModemError.invalidPath(file) }
            let target = destination.appendingPathComponent(file.lastPathComponent)
            // link is atomic and never replaces an existing file or symlink.
            guard chmod(file.path, 0o600) == 0, link(file.path, target.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return target
        }
    }

    deinit {
        cancel()
        try? FileManager.default.removeItem(at: staging)
    }
}
