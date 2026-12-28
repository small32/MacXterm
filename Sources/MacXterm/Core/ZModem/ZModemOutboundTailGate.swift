import Foundation

/// 自动接管期间识别对端发来的 ZFIN 终止帧。
/// 返回流中直到该帧结束为止应转发给本地引擎的前缀，以及帧后应留给终端的后缀（提示符/迟到尾包）。
struct ZModemInboundTerminationScanner: Equatable {
    private var carry: [UInt8] = []
    private var terminated = false

    var isTerminated: Bool { terminated }

    mutating func reset() {
        carry.removeAll(keepingCapacity: false)
        terminated = false
    }

    /// 入站字节始终完整转发给本地引擎（远端 ZFIN 后的 OO/尾包对端协议引擎可能仍需要）；
    /// 这里只额外识别终止帧位置并返回其后的字节副本，供会话结束后回放终端。
    mutating func consume(_ data: Data) -> (forward: Data, newlyTerminated: Bool, after: Data) {
        if terminated { return (data, false, data) }
        let chunk = [UInt8](data)
        let combined = carry + chunk
        if let end = Self.firstZFINEnd(in: combined) {
            terminated = true
            let suffixCount = combined.count - end
            let after = suffixCount > 0 ? Data(combined.suffix(suffixCount)) : Data()
            carry.removeAll(keepingCapacity: false)
            return (data, true, after)
        }
        carry = Array(combined.suffix(32))
        return (data, false, Data())
    }

    /// 在字节流中找最早结束的完整 ZFIN 帧（十六进制 `** ZDLE B 08...` 或二进制 `** ZDLE A/C 08...`），返回帧尾后的下标。
    static func firstZFINEnd(in bytes: [UInt8]) -> Int? {
        let count = bytes.count
        var i = 0
        while i + 6 <= count {
            if bytes[i] == 0x2A, bytes[i + 1] == 0x2A, bytes[i + 2] == 0x18 {
                let kind = bytes[i + 3]
                if kind == 0x42, bytes[i + 4] == 0x30, bytes[i + 5] == 0x38 {
                    // 十六进制 ZFIN：`**\x18B` + 14 位十六进制（首两位 08）+ 至少一个 CR/LF/0x8a 终止符，可带 XON 等尾随。
                    let hexStart = i + 4
                    let hexEnd = hexStart + 14
                    guard hexEnd <= count else { return nil }
                    var hexOK = true
                    for j in hexStart..<hexEnd where !isHex(bytes[j]) { hexOK = false; break }
                    // 尾随至少是成对的 CR/LF/0x8a（如 `\r\n` 或 `\r\x8a`），可再跟 XON；只有 CR 时继续等下一字节。
                    if hexOK, hexEnd + 1 < count, isHardTrailer(bytes[hexEnd]), isHardTrailer(bytes[hexEnd + 1]) {
                        var end = hexEnd + 2
                        while end < count, end - hexEnd < 4, isAnyTrailer(bytes[end]) { end += 1 }
                        return end
                    }
                } else if kind == 0x41 || kind == 0x43 {
                    guard i + 5 <= count else { return nil }
                    if bytes[i + 4] == 0x08 {
                        let total = kind == 0x41 ? 7 : 9
                        if i + total <= count { return i + total }
                        return nil
                    }
                }
            }
            i += 1
        }
        return nil
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    private static func isHardTrailer(_ byte: UInt8) -> Bool {
        byte == 0x0D || byte == 0x0A || byte == 0x8A
    }

    private static func isAnyTrailer(_ byte: UInt8) -> Bool {
        isHardTrailer(byte) || byte == 0x11
    }

    /// 去掉对端 ZFIN 之后、提示符之前纯协议尾控制（重复 ZFIN、OO、CR/LF/0x8a、CAN/退格清理），
    /// 只把普通终端内容交给尾包过滤窗回放；若全部都是尾控制则返回空。
    static func trimmingLeadingProtocolTail(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var i = 0
        while i < bytes.count {
            if i + 1 < bytes.count, bytes[i] == 0x4F, bytes[i + 1] == 0x4F {
                i += 2
                continue
            }
            if i + 2 < bytes.count, bytes[i] == 0x2A, bytes[i + 1] == 0x2A, bytes[i + 2] == 0x18,
               let end = firstZFINEnd(in: Array(bytes[i...])) {
                i += end
                continue
            }
            if [0x0D, 0x0A, 0x8A, 0x11, 0x18, 0x08, 0x7F].contains(bytes[i]) {
                i += 1
                continue
            }
            break
        }
        return i >= bytes.count ? Data() : Data(bytes[i...])
    }
}

/// 对端 ZFIN 后本地引擎输出的最后收尾闸门：
/// - 接收方向（本地 rz）：只放行对端需要的第一个完整 ZFIN 应答，丢弃 lrzsz 连发的其余 ZFIN 副本及 OO；
/// - 发送方向（本地 sz）：只放行第一个完整 `OO`，丢弃重复尾帧。
/// 在识别到对端 ZFIN 之前原样放行，保证正常协议握手与数据传输不受影响。
struct ZModemOutboundTailGate: Equatable {
    let direction: ZModemDirection
    private(set) var peerDone = false
    private(set) var closed = false
    private var buffer: [UInt8] = []

    init(direction: ZModemDirection) {
        self.direction = direction
    }

    mutating func markPeerDone() {
        peerDone = true
        buffer.removeAll(keepingCapacity: false)
    }

    mutating func reset() {
        peerDone = false
        closed = false
        buffer.removeAll(keepingCapacity: false)
    }

    mutating func consume(_ data: Data) -> Data {
        guard peerDone else { return data }
        guard !closed else { return Data() }
        buffer.append(contentsOf: data)
        switch direction {
        case .receive:
            if let frameRange = Self.firstZFINRange(in: buffer) {
                // 丢弃候选前的零散字节，只输出这一个完整 ZFIN 应答帧。
                let frame = Data(buffer[frameRange])
                closed = true
                buffer.removeAll(keepingCapacity: false)
                return frame
            }
            if buffer.count > 64 {
                closed = true
                buffer.removeAll(keepingCapacity: false)
            }
            return Data()
        case .send:
            if let range = Self.firstOverAndOut(in: buffer) {
                let frame = Data(buffer[range])
                closed = true
                buffer.removeAll(keepingCapacity: false)
                return frame
            }
            if buffer.count > 64 {
                closed = true
                buffer.removeAll(keepingCapacity: false)
            }
            return Data()
        }
    }

    private static func firstOverAndOut(in bytes: [UInt8]) -> Range<Int>? {
        guard bytes.count >= 2 else { return nil }
        for i in 0..<(bytes.count - 1) where bytes[i] == 0x4F && bytes[i + 1] == 0x4F {
            return i..<(i + 2)
        }
        return nil
    }

    /// 返回首个完整十六进制或二进制 ZFIN 帧的范围；与扫描器使用同一套完整性判断。
    private static func firstZFINRange(in bytes: [UInt8]) -> Range<Int>? {
        let count = bytes.count
        var i = 0
        while i + 6 <= count {
            if bytes[i] == 0x2A, bytes[i + 1] == 0x2A, bytes[i + 2] == 0x18 {
                let kind = bytes[i + 3]
                if kind == 0x42, bytes[i + 4] == 0x30, bytes[i + 5] == 0x38 {
                    let hexStart = i + 4
                    let hexEnd = hexStart + 14
                    guard hexEnd <= count else { return nil }
                    var hexOK = true
                    for j in hexStart..<hexEnd where !isHex(bytes[j]) { hexOK = false; break }
                    if hexOK, hexEnd + 1 < count, isHardTrailer(bytes[hexEnd]), isHardTrailer(bytes[hexEnd + 1]) {
                        var end = hexEnd + 2
                        while end < count, end - hexEnd < 4, isAnyTrailer(bytes[end]) { end += 1 }
                        return i..<end
                    }
                } else if kind == 0x41 || kind == 0x43 {
                    guard i + 5 <= count else { return nil }
                    if bytes[i + 4] == 0x08 {
                        let total = kind == 0x41 ? 7 : 9
                        if i + total <= count { return i..<(i + total) }
                        return nil
                    }
                }
            }
            i += 1
        }
        return nil
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    private static func isHardTrailer(_ byte: UInt8) -> Bool {
        byte == 0x0D || byte == 0x0A || byte == 0x8A
    }

    private static func isAnyTrailer(_ byte: UInt8) -> Bool {
        isHardTrailer(byte) || byte == 0x11
    }
}
