import Foundation
import Network
import CoreGraphics

public enum DesktopError: Error, Equatable {
    case invalidBookmark, unsupportedProtocol, unencryptedNotAllowed, authenticationRequired
    case rejected, invalidFrame, unsupportedEncoding, closed, timeout, invalidState
    case invalidTrustAnchor, invalidVNCPassword, authenticationFailed, tlsFailed
}

public struct DesktopEndpoint {
    public let kind: SessionKind
    public let host: String
    public let port: UInt16
    public let username: String?

    public init(bookmark: BookmarkRecord) throws {
        guard let kind = bookmark.kind, kind == .vnc || kind == .rdp,
              let host = bookmark.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty, !host.utf8.contains(0) else { throw DesktopError.invalidBookmark }
        self.kind = kind
        self.host = host
        if bookmark.fields.count > 2, !bookmark.fields[2].isEmpty {
            guard let port = bookmark.port, port != 0 else { throw DesktopError.invalidBookmark }
            self.port = port
        } else {
            port = kind == .vnc ? 5900 : 3389
        }
        username = kind == .rdp ? bookmark.user : nil
    }
}

public struct VNCFrame {
    public let width: Int
    public let height: Int
    public internal(set) var rgba: Data

    public var image: CGImage? {
        guard let provider = CGDataProvider(data: rgba as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

private extension FixedWidthInteger {
    var wire: [UInt8] { withUnsafeBytes(of: bigEndian) { Array($0) } }
}

/// Run connect and nextFrame serially on a worker; input and close may run on another queue.
public final class VNCClient {
    private let connection: NWConnection
    private let state = NSLock()
    private var started = false
    private var closed = false
    private var dimensions: (Int, Int)?
    private var frame: VNCFrame?
    private var pending = Data()
    private let waiter = NSLock()
    private var active: Reply?
    private var incremental = false
    private var tlsPassword: (() throws -> String)?
    private let encrypted: Bool
    private var decoder: VNCEncodingDecoder?
    private var pointerX = 0
    private var pointerY = 0

    /// TLS wraps RFB from byte zero; this is not an in-band VeNCrypt upgrade.
    public init(endpoint: DesktopEndpoint, trustedRootDER: Data? = nil,
                tlsPassword: @escaping () throws -> String) throws {
        guard endpoint.kind == .vnc else { throw DesktopError.unsupportedProtocol }
        let parameters = try VNCAuthentication.parameters(host: endpoint.host, trustedRootDER: trustedRootDER)
        connection = NWConnection(host: NWEndpoint.Host(endpoint.host),
                                  port: NWEndpoint.Port(rawValue: endpoint.port)!, using: parameters)
        self.tlsPassword = tlsPassword
        encrypted = true
    }

    public init(endpoint: DesktopEndpoint, allowUnencryptedNone: Bool = false) throws {
        guard endpoint.kind == .vnc else { throw DesktopError.unsupportedProtocol }
        guard allowUnencryptedNone else { throw DesktopError.unencryptedNotAllowed }
        connection = NWConnection(host: NWEndpoint.Host(endpoint.host),
                                  port: NWEndpoint.Port(rawValue: endpoint.port)!, using: .tcp)
        encrypted = false
    }

    deinit { close() }

    public func close() {
        state.withLock {
            closed = true
            dimensions = nil
        }
        connection.cancel()
        waiter.withLock { active }?.wake()
    }

    public func connect() throws -> String {
        try state.withLock {
            guard !started, !closed else { throw DesktopError.invalidState }
            started = true
            connection.start(queue: DispatchQueue(label: "MacXterm.VNC"))
        }
        let password = tlsPassword
        tlsPassword = nil
        var bannerReceived = false
        do {
            let banner = Data("RFB 003.008\n".utf8)
            let first = try read(12)
            guard first == banner else {
                // A TLS-first handshake on an unencrypted port fails during receive;
                // after the TLS security barrier, a non-RFB peer is a protocol error.
                if encrypted && pending.isEmpty { throw DesktopError.tlsFailed }
                throw DesktopError.unsupportedProtocol
            }
            bannerReceived = true
            try write(Array(banner))
            let count = Int(try number(UInt8.self))
            guard count > 0 else { throw DesktopError.rejected }
            let securityType: UInt8 = password == nil ? 1 : 2
            guard try read(count).contains(securityType) else { throw DesktopError.authenticationRequired }
            try write([securityType])
            if let password {
                let challenge = try read(16)
                let response = try VNCAuthentication.response(challenge: challenge, password: password())
                try write(response)
                guard try number(UInt32.self) == 0 else { throw DesktopError.authenticationFailed }
            } else {
                guard try number(UInt32.self) == 0 else { throw DesktopError.rejected }
            }
            let width = Int(try number(UInt16.self))
            let height = Int(try number(UInt16.self))
            guard width > 0, height > 0, width * height <= 16_777_216 else { throw DesktopError.invalidFrame }
            _ = try read(16)
            let length = Int(try number(UInt32.self))
            guard length <= 65536 else { throw DesktopError.invalidFrame }
            let name = String(decoding: try read(length), as: UTF8.self)
            // Little-endian true color, channel shifts 0/8/16 yield RGBX in memory.
            try write([0,0,0,0, 32,24,0,1, 0,255,0,255,0,255, 0,8,16,0,0,0])
            // 偏好顺序：Tight(7)、ZRLE(16)、Hextile(5)、CopyRect(1)、Raw(0)。
            try write(VNCEncodingID.setEncodingsMessage)

            frame = VNCFrame(width: width, height: height, rgba: Data(count: width * height * 4))
            decoder = VNCEncodingDecoder(width: width, height: height)
            try state.withLock {
                guard !closed else { throw DesktopError.closed }
                dimensions = (width, height)
                pointerX = 0
                pointerY = 0
            }
            return name
        } catch {
            close()
            // 仅当 TLS-first 握手尚未读到 RFB banner 时把断连/重置视为 TLS 失败；
            // 已读到 banner 后的关闭是普通连接断开，不应误报 TLS 错误。
            if encrypted, !bannerReceived, (error as? DesktopError) == .closed { throw DesktopError.tlsFailed }
            throw error
        }
    }

    public func nextFrame() throws -> VNCFrame {
        guard let (width, height) = state.withLock({ dimensions }) else { throw DesktopError.invalidState }
        do {
            let isIncremental = incremental
            try write([3, isIncremental ? 1 : 0, 0,0,0,0] + UInt16(width).wire + UInt16(height).wire)
            while true {
                let type = try read(1, idle: incremental)[0]
                switch type {
                case 0:
                    _ = try read(1)
                    let count = try number(UInt16.self)
                    guard count <= 4096 else { throw DesktopError.invalidFrame }
                    for _ in 0..<count { try update(width: width, height: height) }
                    incremental = true
                    return frame!
                case 2: continue
                case 3:
                    _ = try read(3)
                    let size = Int(try number(UInt32.self))
                    guard size <= 1_048_576 else { throw DesktopError.invalidFrame }
                    _ = try read(size)
                default: throw DesktopError.unsupportedProtocol
                }
            }
        } catch {
            close()
            throw error
        }
    }

    private func update(width: Int, height: Int) throws {
        let x = Int(try number(UInt16.self))
        let y = Int(try number(UInt16.self))
        let w = Int(try number(UInt16.self))
        let h = Int(try number(UInt16.self))
        let encoding = Int32(bitPattern: try number(UInt32.self))
        guard w > 0, h > 0, x + w <= width, y + h <= height else { throw DesktopError.invalidFrame }
        guard let decoder, frame != nil else { throw DesktopError.invalidState }
        var reader = VNCByteReader { [weak self] count in
            guard let self else { throw DesktopError.closed }
            return Array(try self.read(count))
        }
        try decoder.decodeRectangle(x: x, y: y, width: w, height: h, encoding: encoding,
                                    reader: &reader, framebuffer: &frame!.rgba)
    }

    public func sendKey(_ keysym: UInt32, down: Bool) throws {
        guard state.withLock({ dimensions != nil }) else { throw DesktopError.invalidState }
        try write([4, down ? 1 : 0, 0,0] + keysym.wire)
    }

    public func sendPointer(x: Int, y: Int, buttons: UInt8) throws {
        let point: (UInt16, UInt16) = try state.withLock {
            guard let (w, h) = dimensions else { throw DesktopError.invalidState }
            let clampedX = UInt16(min(w - 1, max(0, x)))
            let clampedY = UInt16(min(h - 1, max(0, y)))
            pointerX = Int(clampedX)
            pointerY = Int(clampedY)
            return (clampedX, clampedY)
        }
        try write([5, buttons] + point.0.wire + point.1.wire)
    }

    /// 单次滚轮调用每个轴最多发送的步数，避免异常输入产生无界事件。
    public static let maxWheelStepsPerAxis = 64

    /// 在当前指针位置发送成对的 VNC 滚轮按下/释放事件（button-mask 随后归零，坐标不变）。
    /// dy > 0 为向上滚动（按钮 4，mask 8）；dy < 0 为向下（按钮 5，mask 16）；
    /// dx > 0 为向右（按钮 7，mask 64）；dx < 0 为向左（按钮 6，mask 32）。每单位发送一组按下/释放。
    /// 同时含纵向与横向时先发纵向再发横向；每轴单次最多 64 步。
    public func sendWheel(dx: Int, dy: Int) throws {
        let point: (UInt16, UInt16) = try state.withLock {
            guard dimensions != nil else { throw DesktopError.invalidState }
            return (UInt16(pointerX), UInt16(pointerY))
        }
        let horizontal = min(max(dx, -Self.maxWheelStepsPerAxis), Self.maxWheelStepsPerAxis)
        let vertical = min(max(dy, -Self.maxWheelStepsPerAxis), Self.maxWheelStepsPerAxis)
        guard horizontal != 0 || vertical != 0 else { return }
        var bytes: [UInt8] = []
        func append(_ steps: Int, positive: UInt8, negative: UInt8) {
            guard steps != 0 else { return }
            let mask = steps > 0 ? positive : negative
            for _ in 0..<abs(steps) {
                bytes.append(contentsOf: [5, mask] + point.0.wire + point.1.wire)
                bytes.append(contentsOf: [5, 0] + point.0.wire + point.1.wire)
            }
        }
        append(vertical, positive: 8, negative: 16)
        append(horizontal, positive: 64, negative: 32)
        try write(bytes)
    }

    private func number<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        try read(MemoryLayout<T>.size).reduce(0) { ($0 << 8) | T($1) }
    }

    private func read(_ size: Int, idle: Bool = false) throws -> Data {
        var result = Data()
        result.reserveCapacity(size)
        while result.count < size {
            if pending.isEmpty {
                let response = Reply()
                waiter.withLock { active = response }
                defer { waiter.withLock { active = nil } }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                    response.finish(data, error)
                }
                pending = try response.wait(idle: idle)
                guard !pending.isEmpty else { throw DesktopError.closed }
            }
            let count = min(size - result.count, pending.count)
            result.append(pending.prefix(count))
            pending.removeFirst(count)
        }
        return result
    }

    private func write(_ bytes: [UInt8]) throws {
        let response = Reply()
        connection.send(content: Data(bytes), completion: .contentProcessed { response.finish(nil, $0) })
        do { _ = try response.wait() } catch { close(); throw error }
    }

    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private let done = DispatchSemaphore(value: 0)
        private var data: Data?
        private var error: NWError?
        private var closed = false

        func finish(_ data: Data?, _ error: NWError?) {
            lock.withLock { guard !closed else { return }; self.data = data; self.error = error; closed = true }
            done.signal()
        }

        func wake() {
            lock.withLock { guard !closed else { return }; self.error = .posix(.ECANCELED); closed = true }
            done.signal()
        }

        func wait(idle: Bool = false) throws -> Data {
            guard done.wait(timeout: idle ? .distantFuture : .now() + 10) == .success else {
                lock.withLock { closed = true }
                throw DesktopError.timeout
            }
            return try lock.withLock {
                if error == .posix(.ECANCELED) { throw DesktopError.closed }
                if case .tls? = error { throw DesktopError.tlsFailed }
                if let error {
                    // 对端正常关闭、重置或管道断开都视为连接已关闭，避免把 POSIX 错误码泄漏给调用方。
                    if case .posix(let code) = error, code == .ECONNRESET || code == .EPIPE || code == .ENOTCONN {
                        throw DesktopError.closed
                    }
                    throw error
                }
                return data ?? Data()
            }
        }
    }
}
