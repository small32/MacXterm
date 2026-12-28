import Darwin
import Foundation

struct SerialConfiguration: Equatable, Sendable {
    enum Parity: Sendable { case none, odd, even }
    enum FlowControl: Sendable { case none, rtsCts, xonXoff }

    var baudRate = 115200
    var dataBits = 8
    var stopBits = 1
    var parity: Parity = .none
    var flowControl: FlowControl = .none

    func apply(to settings: inout termios) throws {
        guard baudRate > 0, (5...8).contains(dataBits), (1...2).contains(stopBits) else {
            throw SerialPort.Error.invalidConfiguration
        }
        cfmakeraw(&settings)
        settings.c_cflag = tcflag_t(CLOCAL | CREAD | [CS5, CS6, CS7, CS8][dataBits - 5])
        settings.c_iflag = 0
        if stopBits == 2 { settings.c_cflag |= tcflag_t(CSTOPB) }
        if parity != .none {
            settings.c_cflag |= tcflag_t(PARENB)
            if parity == .odd { settings.c_cflag |= tcflag_t(PARODD) }
            settings.c_iflag |= tcflag_t(INPCK)
        }
        switch flowControl {
        case .none: break
        case .rtsCts: settings.c_cflag |= tcflag_t(CRTSCTS)
        case .xonXoff: settings.c_iflag |= tcflag_t(IXON | IXOFF)
        }
        settings.c_cc.16 = 1 // Darwin VMIN
        settings.c_cc.17 = 0 // Darwin VTIME
        guard cfsetspeed(&settings, speed_t(baudRate)) == 0 else { throw SerialPort.Error.system(errno) }
    }
}

final class SerialPort: @unchecked Sendable {
    enum Error: Swift.Error, Equatable {
        case invalidPath, invalidConfiguration, closed, system(Int32)
    }

    private let fd: Int32
    private let source: DispatchSourceRead
    private let lock = NSLock()
    private var closed = false
    private var failure: Error?
    var isOpen: Bool { lock.withLock { !closed } }

    init(path: String, configuration: SerialConfiguration = .init(),
         onOutput: @escaping (Data) -> Void, onClose: @escaping (Error?) -> Void = { _ in }) throws {
        guard path.hasPrefix("/dev/cu.") || path.hasPrefix("/dev/tty.") || path.hasPrefix("/dev/ttys"),
              !path.dropFirst(5).contains("/"), !path.utf8.contains(0) else { throw Error.invalidPath }
        let descriptor = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw Error.system(errno) }
        var original = termios()
        do {
            // Darwin PTYs can accept another open even after TIOCEXCL.
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0,
                  tcgetattr(descriptor, &original) == 0 else { throw Error.system(errno) }
            var settings = original
            try configuration.apply(to: &settings)
            guard ioctl(descriptor, TIOCEXCL) == 0 else { throw Error.system(errno) }
            guard tcsetattr(descriptor, TCSANOW, &settings) == 0 else {
                let error = Error.system(errno)
                _ = ioctl(descriptor, TIOCNXCL)
                throw error
            }
        } catch {
            Darwin.close(descriptor)
            throw error
        }
        fd = descriptor
        let queue = DispatchQueue(label: "macxterm.serial.read", qos: .userInitiated)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, self.isOpen else { return }
            var bytes = [UInt8](repeating: 0, count: 8192)
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count > 0 {
                onOutput(Data(bytes.prefix(count)))
            } else if count == 0 {
                self.close()
            } else if errno != EINTR && errno != EAGAIN {
                self.finish(.system(errno))
            }
        }
        // Dispatch may still be reading until its cancellation handler runs.
        source.setCancelHandler { [weak self] in
            _ = tcsetattr(descriptor, TCSANOW, &original)
            _ = ioctl(descriptor, TIOCNXCL)
            Darwin.close(descriptor)
            onClose(self?.failure)
        }
        source.resume()
    }

    deinit { close() }

    func close() { finish(nil) }

    private func finish(_ error: Error?) {
        lock.withLock {
            guard !closed else { return }
            closed = true
            failure = error
            source.cancel()
        }
    }

    /// 非阻塞端口上写满整帧：EAGAIN 时用 poll(POLLOUT) 等待，直到全部写出、端口关闭或超时。
    /// ZModem 二进制帧不能容忍部分写被静默丢弃。
    func writeAll(_ data: Data, timeout: TimeInterval = 5) -> Bool {
        guard !data.isEmpty else { return true }
        let deadline = Date().addingTimeInterval(max(0.1, timeout))
        var offset = 0
        while offset < data.count {
            guard isOpen else { return false }
            do {
                let written = try write(Data(data[offset...]))
                if written > 0 {
                    offset += written
                    continue
                }
            } catch {
                return false
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let waitMs = Int32(max(1, min(200, deadline.timeIntervalSinceNow * 1000)))
            if poll(&pfd, 1, waitMs) <= 0 && Date() >= deadline { return false }
        }
        return true
    }

    /// Nonblocking; retry the unwritten suffix when the device is ready.
    func write(_ data: Data) throws -> Int {
        try lock.withLock {
            guard !closed else { throw Error.closed }
            return try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    if count == 0 || (count < 0 && errno == EAGAIN) { break }
                    guard count > 0 else { throw Error.system(errno) }
                    offset += count
                }
                return offset
            }
        }
    }
}
