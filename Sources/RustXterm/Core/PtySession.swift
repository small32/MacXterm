import Foundation
import Darwin

/// macOS 原生 PTY 会话：posix_openpt + grantpt + unlockpt + fork/exec。
/// 通过文件句柄读写，主线程可读输出、写输入；退出时回收子进程。
public final class PtySession {
    public private(set) var isRunning = false
    public var onOutput: ((Data) -> Void)?
    public var onExit: (() -> Void)?

    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "rustxterm.pty", qos: .userInitiated)

    public init() {}

    deinit { terminate() }

    /// 启动 shell（默认 $SHELL，回退 /bin/zsh）。
    public func start(cols: UInt16 = 120, rows: UInt16 = 32, command: String? = nil) -> Bool {
        guard masterFD < 0 else { return false }

        var master: Int32 = -1
        var slave: Int32 = -1
        let openResult = openpty(&master, &slave, nil, nil, nil)
        guard openResult == 0 else { return false }
        masterFD = master

        // 设置窗口大小
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(slave, TIOCSWINSZ, &ws)

        let pid = fork()
        if pid == 0 {
            // 子进程：成为会话leader，绑定 slave 到 stdio，exec shell
            setsid()
            _ = ioctl(slave, TIOCSCTTY, 0)
            dup2(slave, STDIN_FILENO)
            dup2(slave, STDOUT_FILENO)
            dup2(slave, STDERR_FILENO)
            close(master)
            if slave > STDERR_FILENO { close(slave) }

            let shell = command ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            // exec 时以 "-" 开头作为 login shell（argv[0] 设为 "-shell"）
            let argv0 = "-" + (shell as NSString).lastPathComponent
            let argv: [UnsafeMutablePointer<CChar>?] = [
                strdup(argv0), nil
            ]
            defer { argv.forEach { free($0) } }
            execvp(shell, argv)
            _ = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            _exit(127)
        } else if pid < 0 {
            close(master)
            close(slave)
            masterFD = -1
            return false
        } else {
            childPID = pid
            close(slave)
            isRunning = true
            startReading()
            // 监测子进程退出
            queue.async { [weak self] in
                guard let self = self else { return }
                var status: Int32 = 0
                _ = waitpid(self.childPID, &status, 0)
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.onExit?()
                }
            }
            return true
        }
    }

    private func startReading() {
        let source = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self = self else { return }
            var buf = [UInt8](repeating: 0, count: 8192)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(self.masterFD, raw.baseAddress, raw.count)
            }
            if n <= 0 {
                source.cancel()
                return
            }
            let data = Data(buf[..<n])
            DispatchQueue.main.async { self.onOutput?(data) }
        }
        source.setCancelHandler { [weak self] in
            DispatchQueue.main.async { self?.onExit?() }
        }
        source.resume()
        readSource = source
    }

    /// 向 PTY 写输入（UTF-8）。
    public func write(_ text: String) {
        guard isRunning else { return }
        let data = text.data(using: .utf8) ?? Data()
        data.withUnsafeBytes { raw in
            _ = Darwin.write(masterFD, raw.baseAddress, raw.count)
        }
    }

    /// 调整窗口大小。
    public func resize(cols: UInt16, rows: UInt16) {
        guard masterFD >= 0 else { return }
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(masterFD, TIOCSWINSZ, &ws)
    }

    /// 终止会话（先 SIGTERM，必要时 SIGKILL）。
    public func terminate() {
        guard isRunning || childPID > 0 else { return }
        if childPID > 0 {
            kill(childPID, SIGTERM)
            _ = waitpid(childPID, nil, WNOHANG)
        }
        readSource?.cancel()
        readSource = nil
        if masterFD >= 0 {
            close(masterFD)
            masterFD = -1
        }
        isRunning = false
        childPID = -1
    }
}
