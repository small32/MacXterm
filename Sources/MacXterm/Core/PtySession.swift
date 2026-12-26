import Foundation
import Darwin
import AppKit

/// macOS 原生 PTY 会话：forkpty/exec。
/// 读输出、写输入在主线程外完成，回调派发到主线程；退出时回收子进程。
/// 提供窗口尺寸同步（TIOCSWINSZ → SIGWINCH）与系统剪贴板读写（NSPasteboard）。
public final class PtySession {
    public private(set) var isRunning = false
    public var onOutput: ((Data) -> Void)?
    public var onExit: (() -> Void)?

    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "macxterm.pty.read", qos: .userInitiated)
    private let waitQueue = DispatchQueue(label: "macxterm.pty.wait", qos: .userInitiated)
    private let stateLock = NSLock()
    private var exitNotified = false

    public init() {}

    deinit { terminate() }

    /// 启动 shell（默认 $SHELL，回退 /bin/zsh）。
    public func start(cols: UInt16 = 120, rows: UInt16 = 32, command: String? = nil) -> Bool {
        guard masterFD < 0 else { return false }

        var master: Int32 = -1
        var name = [CChar](repeating: 0, count: 128)
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)

        // forkpty 内部完成 openpty + fork + setsid + TIOCSCTTY + dup2 slave 到 stdio；
        // 子进程侧返回 0，父进程侧返回子进程 PID。
        let pid = forkpty(&master, &name, nil, &ws)
        guard pid >= 0 else { return false }
        masterFD = master

        if pid == 0 {
            // 子进程：exec shell（默认 $SHELL，回退 /bin/zsh）
            let shell = command ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            // 给孩子进程设置终端能力，否则 vim/top 等全屏程序会因 TERM=dumb 退化为无语义屏幕。
            if let term = getenv("TERM"), strcmp(term, "dumb") == 0 {
                setenv("TERM", "xterm-256color", 1)
            } else if getenv("TERM") == nil {
                setenv("TERM", "xterm-256color", 1)
            }
            if getenv("COLORTERM") == nil {
                setenv("COLORTERM", "truecolor", 1)
            }
            // exec 时以 "-" 开头作为 login shell（argv[0] 设为 "-shell"）
            let argv0 = "-" + (shell as NSString).lastPathComponent
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup(argv0), nil]
            execv(shell, argv)
            _exit(127)
        } else {
            childPID = pid
            exitNotified = false
            isRunning = true
            startReading()
            let pid = pid
            // waitpid 必须放在独立线程：不能占用读源所在的串行队列，否则读事件永远得不到执行。
            waitQueue.async { [weak self] in
                var status: Int32 = 0
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                DispatchQueue.main.async {
                    self?.markExited()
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
        source.resume()
        readSource = source
    }

    /// 只触发一次退出回调（读源取消与 waitpid 可能先后到达）。
    private func markExited() {
        stateLock.lock()
        let already = exitNotified
        exitNotified = true
        stateLock.unlock()
        guard !already else { return }
        isRunning = false
        if readSource != nil {
            readSource?.cancel()
            readSource = nil
        }
        if masterFD >= 0 {
            close(masterFD)
            masterFD = -1
        }
        onExit?()
    }

    /// 向 PTY 写输入（UTF-8）。
    public func write(_ text: String) {
        guard isRunning else { return }
        let data = text.data(using: .utf8) ?? Data()
        data.withUnsafeBytes { raw -> Void in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(masterFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n <= 0 { break }
                offset += n
            }
        }
    }

    /// 调整窗口大小。内核会向前台进程组发送 SIGWINCH，程序可据此重绘。
    public func resize(cols: UInt16, rows: UInt16) {
        guard masterFD >= 0, cols > 0, rows > 0 else { return }
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(masterFD, TIOCSWINSZ, &ws)
    }

    // MARK: - 剪贴板（NSPasteboard）

    /// 读取系统剪贴板纯文本；没有文本时返回 nil。
    public static func clipboardText() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    /// 把文本写入系统剪贴板。
    public static func setClipboardText(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// 读取系统剪贴板纯文本（实例方法，便于 UI 通过会话对象访问）。
    public func clipboardText() -> String? {
        Self.clipboardText()
    }

    /// 把文本写入系统剪贴板（实例方法）。
    public func copyToClipboard(_ text: String) {
        Self.setClipboardText(text)
    }

    /// 终止会话（先 SIGTERM，必要时 SIGKILL）。
    public func terminate() {
        guard isRunning || childPID > 0 else { return }
        let pid = childPID
        if pid > 0 {
            kill(pid, SIGTERM)
            // waitQueue 上的 waitpid 负责回收；这里稍等片刻，没退出则升级 SIGKILL。
            var status: Int32 = 0
            var reaped = false
            for _ in 0..<10 {
                if waitpid(pid, &status, WNOHANG) == pid { reaped = true; break }
                usleep(20_000)
            }
            if !reaped { kill(pid, SIGKILL) }
        }
        readSource?.cancel()
        readSource = nil
        stateLock.lock()
        let already = exitNotified
        exitNotified = true
        stateLock.unlock()
        if masterFD >= 0 {
            close(masterFD)
            masterFD = -1
        }
        isRunning = false
        childPID = -1
        if !already {
            DispatchQueue.main.async { [weak self] in self?.onExit?() }
        }
    }
}
