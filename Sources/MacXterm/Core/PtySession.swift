import Foundation
import Darwin
import AppKit

public final class PtySession {
    private final class Master {
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        deinit { Darwin.close(fd) }
    }

    private let queue = DispatchQueue(label: "macxterm.pty", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private var master: Master?
    private var childPID: pid_t?
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var processSource: DispatchSourceProcess?
    private var pending = Data()
    private var outputHandler: ((Data) -> Void)?
    private var exitHandler: (() -> Void)?

    public var processIdentifier: pid_t? { synchronized { childPID } }
    public var isRunning: Bool { processIdentifier != nil }
    public var onOutput: ((Data) -> Void)? {
        get { synchronized { outputHandler } }
        set { synchronized { outputHandler = newValue } }
    }
    public var onExit: (() -> Void)? {
        get { synchronized { exitHandler } }
        set { synchronized { exitHandler = newValue } }
    }

    public init() { queue.setSpecific(key: queueKey, value: ()) }
    deinit { terminate() }

    private func synchronized<T>(_ body: () -> T) -> T {
        // The last reference can be released inside a source handler.
        if DispatchQueue.getSpecific(key: queueKey) != nil { return body() }
        return queue.sync(execute: body)
    }

    public func start(cols: UInt16 = 120, rows: UInt16 = 32, command: String? = nil) -> Bool {
        synchronized {
            guard childPID == nil else { return false }
            var environment = ProcessInfo.processInfo.environment
            let shell = command ?? environment["SHELL"] ?? "/bin/zsh"
            if environment["TERM"] == nil || environment["TERM"] == "dumb" {
                environment["TERM"] = "xterm-256color"
            }
            if environment["COLORTERM"] == nil { environment["COLORTERM"] = "truecolor" }
            // Avoid Foundation and heap allocation in the forked child before exec.
            let argv = [strdup("-" + (shell as NSString).lastPathComponent), nil]
            let env = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer {
                argv.forEach { free($0) }
                env.forEach { free($0) }
            }
            var fd: Int32 = -1
            var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
            let pid = shell.withCString { path in
                argv.withUnsafeBufferPointer { args in
                    env.withUnsafeBufferPointer { variables in
                        let result = forkpty(&fd, nil, nil, &ws)
                        if result == 0 {
                            execve(path, args.baseAddress!, variables.baseAddress!)
                            _exit(127)
                        }
                        return result
                    }
                }
            }
            guard pid > 0 else { return false }
            let device = Master(fd)
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                kill(pid, SIGKILL)
                DispatchQueue.global(qos: .utility).async { _ = Self.reap(pid, options: 0) }
                return false
            }
            childPID = pid
            master = device
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            reader.setEventHandler { [weak self] in
                guard let self, self.master === device else { return }
                self.readOutput(device)
            }
            // Dispatch must unregister both sources before the descriptor can be reused.
            reader.setCancelHandler { withExtendedLifetime(device) {} }
            readSource = reader
            reader.resume()
            let watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            watcher.setEventHandler { [weak self] in
                guard let self, self.master === device else { return }
                self.finish(device, pid: pid, terminate: false)
            }
            processSource = watcher
            watcher.resume()
            if Self.reap(pid, options: WNOHANG) { finish(device, pid: nil, terminate: false) }
            return true
        }
    }

    private func readOutput(_ device: Master, limit: Int = 1) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        var remaining = limit
        while remaining > 0 {
            let count = Darwin.read(device.fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            if count < 0 && errno == EAGAIN { return }
            guard count > 0 else {
                readSource?.cancel()
                readSource = nil
                return
            }
            if let handler = outputHandler {
                let data = Data(buffer.prefix(count))
                DispatchQueue.main.async { handler(data) }
            }
            remaining -= count
        }
    }

    public func write(_ text: String) {
        write(data: Data(text.utf8))
    }

    /// 原样写入字节：ZModem 等二进制协议与 UTF-8 键盘输入共用同一待写队列，不做文本解码。
    public func write(data: Data) {
        guard !data.isEmpty else { return }
        synchronized {
            guard let master else { return }
            pending.append(contentsOf: data)
            if writeSource == nil { flush(master) }
        }
    }

    private func flush(_ device: Master) {
        while !pending.isEmpty {
            let n = pending.withUnsafeBytes { Darwin.write(device.fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN {
                guard writeSource == nil else { return }
                let writer = DispatchSource.makeWriteSource(fileDescriptor: device.fd, queue: queue)
                writer.setEventHandler { [weak self] in
                    guard let self, self.master === device else { return }
                    self.flush(device)
                }
                writer.setCancelHandler { withExtendedLifetime(device) {} }
                writeSource = writer
                writer.resume()
                return
            }
            guard n > 0 else { pending.removeAll(); break }
            pending.removeFirst(n)
        }
        writeSource?.cancel()
        writeSource = nil
    }

    public func resize(cols: UInt16, rows: UInt16) {
        synchronized {
            guard let master, cols > 0, rows > 0 else { return }
            var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(master.fd, TIOCSWINSZ, &ws)
        }
    }

    public static func clipboardText() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    public static func setClipboardText(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    public func clipboardText() -> String? { Self.clipboardText() }
    public func copyToClipboard(_ text: String) { Self.setClipboardText(text) }

    private static func reap(_ pid: pid_t, options: Int32) -> Bool {
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid, &status, options) } while result < 0 && errno == EINTR
        return result == pid || (result < 0 && errno == ECHILD)
    }

    private func finish(_ device: Master, pid: pid_t?, terminate: Bool) {
        readOutput(device, limit: 65536)
        processSource?.cancel()
        processSource = nil
        readSource?.cancel()
        readSource = nil
        writeSource?.cancel()
        writeSource = nil
        pending = Data()
        master = nil
        childPID = nil
        // Detach on the session queue before transferring sole ownership of the PID to the reaper.
        DispatchQueue.global(qos: .utility).async { [handler = exitHandler] in
            if let pid {
                if terminate {
                    Self.stopChild(pid)
                } else {
                    _ = Self.reap(pid, options: 0)
                }
            }
            if let handler { DispatchQueue.main.async { handler() } }
        }
    }

    private static func stopChild(_ pid: pid_t) {
        if reap(pid, options: WNOHANG) { return }
        kill(pid, SIGTERM)
        for _ in 0..<10 {
            if reap(pid, options: WNOHANG) { return }
            usleep(20_000)
        }
        kill(pid, SIGKILL)
        _ = reap(pid, options: 0)
    }

    public func terminate() {
        synchronized {
            guard let pid = childPID, let master else { return }
            finish(master, pid: pid, terminate: true)
        }
    }
}
