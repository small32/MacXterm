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
    private let stateLock = NSLock()
    private var cancellationRequested = false
    private var inputClosed = false

    init(_ direction: Direction,
         tools: [URL]? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment) throws {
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
        guard let tool = Self.locateTool(name: name, explicitDirectories: tools, environment: environment) else {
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

    /// 默认工具查找顺序：MACXTERM_LRZSZ_BIN（显式覆盖，可目录或直接文件）→ /opt/homebrew/bin → /usr/local/bin → PATH 目录。
    /// 所有候选都必须 realpath 解析后是属主/组/其他可执行的真实普通文件，符号链接本身或目录不会被执行。
    static func defaultToolDirectories(environment: [String: String]) -> [URL] {
        var directories: [URL] = ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let path = environment["PATH"] ?? ""
        for entry in path.split(separator: ":", omittingEmptySubsequences: true) {
            let value = String(entry)
            guard value.hasPrefix("/") else { continue }
            let url = URL(fileURLWithPath: value, isDirectory: true)
            if !directories.contains(where: { $0.standardizedFileURL.path == url.standardizedFileURL.path }) {
                directories.append(url)
            }
        }
        return directories
    }

    private static func locateTool(name: String, explicitDirectories: [URL]?, environment: [String: String]) -> URL? {
        if let explicitDirectories {
            for directory in explicitDirectories {
                if let tool = validateTool(directory.appendingPathComponent(name)) { return tool }
            }
            return nil
        }
        if let override = environment["MACXTERM_LRZSZ_BIN"], !override.isEmpty, !override.utf8.contains(0) {
            let overrideURL = URL(fileURLWithPath: override)
            var info = stat()
            if let real = realpath(overrideURL.path, nil) {
                let resolvedURL = URL(fileURLWithPath: String(cString: real))
                free(real)
                if stat(resolvedURL.path, &info) == 0 {
                    let type = info.st_mode & S_IFMT
                    if type == S_IFDIR {
                        if let tool = validateTool(overrideURL.appendingPathComponent(name)) { return tool }
                    } else if type == S_IFREG {
                        // 直接文件：拒绝明显属于反方向的可执行文件，避免把 sz 当 rz 启动；未知名称按显式覆盖接受。
                        let resolvedName = resolvedURL.lastPathComponent
                        let originalName = overrideURL.lastPathComponent
                        let opposite: Set<String> = name == "sz" ? ["rz", "lrz"] : ["sz", "lsz"]
                        if !opposite.contains(resolvedName) && !opposite.contains(originalName),
                           let tool = validateTool(overrideURL) {
                            return tool
                        }
                    }
                }
            }
        }
        for directory in defaultToolDirectories(environment: environment) {
            if let tool = validateTool(directory.appendingPathComponent(name)) { return tool }
        }
        return nil
    }

    private static func validateTool(_ url: URL) -> URL? {
        guard url.isFileURL, !url.path.utf8.contains(0) else { return nil }
        guard let real = realpath(url.path, nil) else { return nil }
        let resolved = String(cString: real)
        free(real)
        var info = stat()
        guard stat(resolved, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, access(resolved, X_OK) == 0 else {
            return nil
        }
        return URL(fileURLWithPath: resolved)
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
        stateLock.withLock { cancellationRequested = true }
        if process.isRunning { process.terminate() }
    }

    /// 协议收尾完成后提前关闭引擎输入（幂等，finish 的关闭共用同一守卫）；引擎读到 EOF 即可退出。
    func closeInputEarly() {
        closeInput()
    }

    private func closeInput() {
        let shouldClose = stateLock.withLock { () -> Bool in
            guard !inputClosed else { return false }
            inputClosed = true
            return true
        }
        guard shouldClose else { return }
        try? input.fileHandleForWriting.close()
    }

    /// 在后台队列有界等待子进程退出，避免异常环境里 waitUntilExit 永久阻塞；超时后 SIGKILL。
    private func waitForTermination(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(5_000)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
    }

    /// Call once after draining output. Only publish complete files after a successful exit.
    func finish() throws -> [URL] {
        defer { try? FileManager.default.removeItem(at: staging) }
        closeInput()
        let wasCancelled = stateLock.withLock { cancellationRequested }
        waitForTermination(timeout: wasCancelled ? 2 : 30)
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw ZModemError.transferFailed(process.terminationStatus)
        }
        guard let destination else { return [] }
        guard !stateLock.withLock({ cancellationRequested }) else { throw CancellationError() }
        let files = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        return try Self.publish(files, to: destination)
    }

    static func publish(_ files: [URL], to destination: URL) throws -> [URL] {
        let targets = try files.map { file in
            try Self.validate(file, type: .typeRegular)
            guard !file.lastPathComponent.hasPrefix(".") else { throw ZModemError.invalidPath(file) }
            let target = destination.appendingPathComponent(file.lastPathComponent)
            var info = stat()
            guard lstat(target.path, &info) != 0 else { throw POSIXError(.EEXIST) }
            guard errno == ENOENT, chmod(file.path, 0o600) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return target
        }
        for (file, target) in zip(files, targets) {
            // link is atomic and never replaces an existing file or symlink.
            guard link(file.path, target.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return targets
    }

    deinit {
        cancel()
        try? FileManager.default.removeItem(at: staging)
    }
}
