import Foundation
import CoreGraphics
import ImageIO
import zlib

extension DesktopError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidBookmark: return "远程桌面书签无效"
        case .unsupportedProtocol: return "远程桌面协议错误或不受支持"
        case .unencryptedNotAllowed: return "不允许未加密的远程桌面连接"
        case .authenticationRequired: return "远程桌面需要身份验证"
        case .rejected: return "远程桌面服务器拒绝了连接"
        case .invalidFrame: return "VNC 帧数据无效、被截断或压缩流损坏"
        case .unsupportedEncoding: return "VNC 使用了不支持的编码、子编码或像素格式"
        case .closed: return "VNC 连接已关闭"
        case .timeout: return "VNC 操作超时"
        case .invalidState: return "VNC 当前状态无效"
        case .invalidTrustAnchor: return "VNC 服务器证书信任锚无效"
        case .invalidVNCPassword: return "VNC 口令必须为 1–8 个可打印 ASCII 字符"
        case .authenticationFailed: return "VNC 身份验证失败"
        case .tlsFailed: return "VNC TLS 握手或证书校验失败"
        }
    }
}

/// RFB 编码编号与客户端在 SetEncodings 中声明的偏好顺序（越靠前越优先）。
enum VNCEncodingID {
    static let raw: Int32 = 0
    static let copyRect: Int32 = 1
    static let hextile: Int32 = 5
    static let tight: Int32 = 7
    static let tightPNG: Int32 = -260
    static let zrle: Int32 = 16
    static let preferred: [Int32] = [tight, tightPNG, zrle, hextile, copyRect, raw]

    static var setEncodingsMessage: [UInt8] {
        var bytes: [UInt8] = [2, 0, UInt8((preferred.count >> 8) & 0xff), UInt8(preferred.count & 0xff)]
        for encoding in preferred {
            let value = UInt32(bitPattern: encoding)
            bytes.append(UInt8((value >> 24) & 0xff))
            bytes.append(UInt8((value >> 16) & 0xff))
            bytes.append(UInt8((value >> 8) & 0xff))
            bytes.append(UInt8(value & 0xff))
        }
        return bytes
    }
}

typealias VNCRGB = (r: UInt8, g: UInt8, b: UInt8)

/// 当前客户端只协商一种像素格式：32bpp、depth 24、小端真彩色、通道位移 0/8/16。
/// 这里保留格式描述，以便正确实现 CPIXEL/TPIXEL 规则；高级编码仅保证该协商格式。
struct VNCPixelFormat: Equatable {
    let bitsPerPixel: Int
    let depth: Int
    let bigEndian: Bool
    let trueColor: Bool
    let redMax: UInt16
    let greenMax: UInt16
    let blueMax: UInt16
    let redShift: UInt8
    let greenShift: UInt8
    let blueShift: UInt8

    static let negotiated = VNCPixelFormat(bitsPerPixel: 32, depth: 24, bigEndian: false, trueColor: true,
                                           redMax: 255, greenMax: 255, blueMax: 255,
                                           redShift: 0, greenShift: 8, blueShift: 16)

    var bytesPerPixel: Int { max(1, (bitsPerPixel + 7) / 8) }

    /// Tight TPIXEL 的三字节 RGB 特例：32bpp、depth 24、三个通道均为完整 8 位。
    var isTightRGB888: Bool {
        trueColor && bitsPerPixel == 32 && depth == 24 && redMax == 255 && greenMax == 255 && blueMax == 255
    }

    private enum CPixelStorage {
        case lowThree
        case highThree
        case full(Int)
    }

    private var maxPixelValue: UInt32 {
        (UInt32(redMax) << redShift) | (UInt32(greenMax) << greenShift) | (UInt32(blueMax) << blueShift)
    }

    /// 见 RFB ZRLE/TRLE 的 CPIXEL 规则：32bpp、depth<=24 且通道位可放入低/高 3 字节时只传 3 字节。
    private var cpixelStorage: CPixelStorage {
        guard trueColor, bitsPerPixel == 32, depth <= 24 else { return .full(bytesPerPixel) }
        let maxPixel = maxPixelValue
        let fitsLowThree = maxPixel < (1 << 24)
        let fitsHighThree = (maxPixel & 0xff) == 0
        if fitsLowThree && fitsHighThree { return .lowThree }
        if fitsLowThree { return bigEndian ? .highThree : .lowThree }
        if fitsHighThree { return bigEndian ? .lowThree : .highThree }
        return .full(bytesPerPixel)
    }

    var bytesPerCPixel: Int {
        switch cpixelStorage {
        case .lowThree, .highThree: return 3
        case .full(let count): return count
        }
    }

    private func scaled(_ component: UInt32, max value: UInt16) -> UInt8 {
        guard value > 0 else { return 0 }
        if value == 255 { return UInt8(component & 0xff) }
        return UInt8((component * 255 + UInt32(value) / 2) / UInt32(value))
    }

    private func rgba(fromValue value: UInt32) throws -> VNCRGB {
        guard trueColor else { throw DesktopError.unsupportedEncoding }
        let r = (value >> redShift) & UInt32(redMax)
        let g = (value >> greenShift) & UInt32(greenMax)
        let b = (value >> blueShift) & UInt32(blueMax)
        return (scaled(r, max: redMax), scaled(g, max: greenMax), scaled(b, max: blueMax))
    }

    /// 解码完整 PIXEL（Hextile/Raw 使用）。
    func rgba(fromPixelBytes bytes: [UInt8]) throws -> VNCRGB {
        guard bytes.count >= bytesPerPixel else { throw DesktopError.invalidFrame }
        if self == .negotiated { return (bytes[0], bytes[1], bytes[2]) }
        var value: UInt32 = 0
        if bigEndian {
            for byte in bytes.prefix(bytesPerPixel) { value = (value << 8) | UInt32(byte) }
        } else {
            for byte in bytes.prefix(bytesPerPixel).reversed() { value = (value << 8) | UInt32(byte) }
        }
        return try rgba(fromValue: value)
    }

    /// 解码 CPIXEL（ZRLE 使用）。
    func rgba(fromCPixelBytes bytes: [UInt8]) throws -> VNCRGB {
        if self == .negotiated {
            guard bytes.count >= 3 else { throw DesktopError.invalidFrame }
            return (bytes[0], bytes[1], bytes[2])
        }
        switch cpixelStorage {
        case .lowThree:
            guard bytes.count >= 3 else { throw DesktopError.invalidFrame }
            return try rgba(fromValue: UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16))
        case .highThree:
            guard bytes.count >= 3 else { throw DesktopError.invalidFrame }
            return try rgba(fromValue: (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8))
        case .full(let count):
            return try rgba(fromPixelBytes: Array(bytes.prefix(count)))
        }
    }

    /// 解码 Tight TPIXEL：符合条件的 888 格式固定为 R、G、B 三字节。
    func rgba(fromTPixelBytes bytes: [UInt8]) throws -> VNCRGB {
        if isTightRGB888 {
            guard bytes.count >= 3 else { throw DesktopError.invalidFrame }
            return (bytes[0], bytes[1], bytes[2])
        }
        return try rgba(fromPixelBytes: Array(bytes.prefix(bytesPerPixel)))
    }

    func readPixel(from reader: inout VNCByteReader) throws -> VNCRGB {
        let bytes = try reader.read(bytesPerPixel)
        return try rgba(fromPixelBytes: bytes)
    }

    func readCPixel(from reader: inout VNCByteReader) throws -> VNCRGB {
        let bytes = try reader.read(bytesPerCPixel)
        return try rgba(fromCPixelBytes: bytes)
    }

    func readTPixel(from reader: inout VNCByteReader) throws -> VNCRGB {
        let count = isTightRGB888 ? 3 : bytesPerPixel
        let bytes = try reader.read(count)
        return try rgba(fromTPixelBytes: bytes)
    }
}

/// 同时支持内存字节数组（单元测试）与按需从连接读取（真实 RFB 流）。
struct VNCByteReader {
    private var storage: [UInt8] = []
    private var pushback: [UInt8] = []
    private var offset = 0
    private let stream: ((Int) throws -> [UInt8])?

    init(bytes: [UInt8]) {
        storage = bytes
        stream = nil
    }

    init(data: Data) {
        storage = Array(data)
        stream = nil
    }

    init(stream: @escaping (Int) throws -> [UInt8]) {
        self.stream = stream
    }

    var remaining: Int { storage.count - offset }

    mutating func read(_ count: Int) throws -> [UInt8] {
        guard count >= 0 else { throw DesktopError.invalidFrame }
        if count == 0 { return [] }
        if !pushback.isEmpty {
            let take = min(count, pushback.count)
            let head = Array(pushback.prefix(take))
            pushback.removeFirst(take)
            if take == count { return head }
            return head + (try read(count - take))
        }
        if let stream {
            let bytes = try stream(count)
            guard bytes.count == count else { throw DesktopError.invalidFrame }
            return bytes
        }
        guard count <= storage.count - offset else { throw DesktopError.invalidFrame }
        let result = Array(storage[offset..<(offset + count)])
        offset += count
        return result
    }

    /// 把已读字节退回流前端，供 Tight 子编码按内容区分 PNG 与原始数据。
    mutating func pushBack(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        pushback.insert(contentsOf: bytes, at: 0)
    }

    mutating func readByte() throws -> UInt8 {
        if !pushback.isEmpty { return pushback.removeFirst() }
        if stream == nil {
            guard offset < storage.count else { throw DesktopError.invalidFrame }
            let byte = storage[offset]
            offset += 1
            return byte
        }
        return try read(1)[0]
    }

    mutating func readUInt16() throws -> Int {
        let bytes = try read(2)
        return (Int(bytes[0]) << 8) | Int(bytes[1])
    }

    mutating func readUInt32() throws -> Int {
        let bytes = try read(4)
        return (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
    }
}

/// zlib 包装的原始 DEFLATE 增量解压器；支持长期不结束的流（Z_SYNC_FLUSH）与 raw deflate。
final class VNCZlibInflateStream {
    private var stream = z_stream()
    private var initialized = false
    private(set) var finished = false

    deinit {
        if initialized { inflateEnd(&stream) }
    }

    func reset(rawDeflate: Bool) throws {
        if initialized {
            inflateEnd(&stream)
            initialized = false
        }
        stream = z_stream()
        finished = false
        let windowBits: Int32 = rawDeflate ? -MAX_WBITS : MAX_WBITS
        let status = inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw DesktopError.invalidFrame }
        initialized = true
    }

    private func invalidate() {
        if initialized {
            inflateEnd(&stream)
            initialized = false
        }
        stream = z_stream()
        finished = false
    }

    func inflate(_ input: [UInt8], maxOutput: Int) throws -> [UInt8] {
        guard initialized, !finished else { throw DesktopError.invalidState }
        guard !input.isEmpty else { return [] }
        guard maxOutput >= 0 else { throw DesktopError.invalidFrame }
        let chunkSize = 65536
        let outPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { outPtr.deallocate() }
        var output: [UInt8] = []
        output.reserveCapacity(min(maxOutput, chunkSize))
        do {
            var reachedEnd = false
            try input.withUnsafeBufferPointer { inputBuffer in
                guard let base = inputBuffer.baseAddress else { return }
                stream.next_in = UnsafeMutablePointer(mutating: base)
                stream.avail_in = uInt(input.count)
                while true {
                    stream.next_out = outPtr
                    stream.avail_out = uInt(chunkSize)
                    let status = zlib.inflate(&stream, Z_NO_FLUSH)
                    let produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        guard produced <= maxOutput - output.count else { throw DesktopError.invalidFrame }
                        output.append(contentsOf: UnsafeBufferPointer(start: outPtr, count: produced))
                    }
                    switch status {
                    case Z_STREAM_END:
                        reachedEnd = true
                        return
                    case Z_OK:
                        if produced == 0 && stream.avail_in > 0 { throw DesktopError.invalidFrame }
                        if stream.avail_in == 0 && stream.avail_out > 0 { return }
                    case Z_BUF_ERROR:
                        if produced == 0 {
                            if stream.avail_in == 0 { return }
                            throw DesktopError.invalidFrame
                        }
                        if stream.avail_in == 0 && stream.avail_out > 0 { return }
                    default:
                        throw DesktopError.invalidFrame
                    }
                }
            }
            stream.next_in = nil
            stream.avail_in = 0
            stream.next_out = nil
            stream.avail_out = 0
            finished = reachedEnd
            return output
        } catch {
            invalidate()
            throw error
        }
    }
}

/// RFC1950 zlib 头校验：CMF 方法为 deflate、窗口 <=32K、FCHECK 正确。
func vncLooksLikeZlibHeader(_ bytes: [UInt8]) -> Bool {
    guard bytes.count >= 2 else { return false }
    let cmf = Int(bytes[0])
    let flg = Int(bytes[1])
    guard (cmf & 0x0f) == 8, (cmf >> 4) <= 7 else { return false }
    return (cmf * 256 + flg) % 31 == 0
}

/// 可跨矩形延续的单条 DEFLATE 流；优先延续现有流，仅在无流、正常结束或带头回退成功时采用新流。
final class VNCPersistentZlibStream {
    private var inflater: VNCZlibInflateStream?

    func reset() {
        inflater = nil
    }

    func inflate(_ input: [UInt8], maxOutput: Int) throws -> [UInt8] {
        let hasHeader = vncLooksLikeZlibHeader(input)
        if let active = inflater, !active.finished {
            do {
                return try active.inflate(input, maxOutput: maxOutput)
            } catch {
                inflater = nil
                guard hasHeader else { throw error }
            }
        } else {
            inflater = nil
        }
        let candidate = VNCZlibInflateStream()
        try candidate.reset(rawDeflate: !hasHeader)
        let output = try candidate.inflate(input, maxOutput: maxOutput)
        inflater = candidate
        return output
    }
}

/// Tight 每条连接最多四条持久 zlib 流（0…3），由压缩控制字节选择与重置。
final class VNCTightStreamState {
    private let streams: [VNCPersistentZlibStream] = (0..<4).map { _ in VNCPersistentZlibStream() }

    func reset(_ index: Int) {
        guard streams.indices.contains(index) else { return }
        streams[index].reset()
    }

    func inflate(streamID: Int, input: [UInt8], maxOutput: Int) throws -> [UInt8] {
        guard streams.indices.contains(streamID) else { throw DesktopError.unsupportedEncoding }
        return try streams[streamID].inflate(input, maxOutput: maxOutput)
    }
}

/// 纯解码层：输入 RFB 矩形负载，输出/更新 RGBA 帧缓冲。不持有网络状态，便于独立测试。
final class VNCEncodingDecoder {
    static let defaultMaxJPEGSourcePixels = 24_000_000
    static let defaultMaxJPEGSourceEdge = 8192
    static let defaultMaxJPEGSourceToTargetRatio = 8

    let width: Int
    let height: Int
    let format: VNCPixelFormat
    let maxJPEGSourcePixels: Int
    let maxJPEGSourceEdge: Int
    let maxJPEGSourceToTargetRatio: Int
    private let zrleStream = VNCPersistentZlibStream()
    private let tightState = VNCTightStreamState()

    init(width: Int, height: Int, format: VNCPixelFormat = .negotiated,
         maxJPEGSourcePixels: Int = VNCEncodingDecoder.defaultMaxJPEGSourcePixels,
         maxJPEGSourceEdge: Int = VNCEncodingDecoder.defaultMaxJPEGSourceEdge,
         maxJPEGSourceToTargetRatio: Int = VNCEncodingDecoder.defaultMaxJPEGSourceToTargetRatio) {
        self.width = width
        self.height = height
        self.format = format
        self.maxJPEGSourcePixels = maxJPEGSourcePixels
        self.maxJPEGSourceEdge = maxJPEGSourceEdge
        self.maxJPEGSourceToTargetRatio = maxJPEGSourceToTargetRatio
    }

    func decodeRectangle(x: Int, y: Int, width w: Int, height h: Int, encoding: Int32,
                         reader: inout VNCByteReader, framebuffer: inout Data) throws {
        guard w > 0, h > 0, x >= 0, y >= 0, x + w <= width, y + h <= height else {
            throw DesktopError.invalidFrame
        }
        let expected = width * height * 4
        guard framebuffer.count == expected else { throw DesktopError.invalidFrame }
        try framebuffer.withUnsafeMutableBytes { raw in
            let fb = raw.bindMemory(to: UInt8.self)
            switch encoding {
            case VNCEncodingID.raw:
                try decodeRaw(x: x, y: y, w: w, h: h, reader: &reader, fb: fb)
            case VNCEncodingID.copyRect:
                try decodeCopyRect(x: x, y: y, w: w, h: h, reader: &reader, fb: fb)
            case VNCEncodingID.hextile:
                try decodeHextile(x: x, y: y, w: w, h: h, reader: &reader, fb: fb)
            case VNCEncodingID.zrle:
                try decodeZRLE(x: x, y: y, w: w, h: h, reader: &reader, fb: fb)
            case VNCEncodingID.tight, VNCEncodingID.tightPNG:
                // TightPNG(-260) 只是协商声明：服务器仍按 Tight 线格式发送矩形，PNG 负载走 0x0A 子编码。
                try decodeTight(x: x, y: y, w: w, h: h, reader: &reader, fb: fb)
            default:
                throw DesktopError.unsupportedEncoding
            }
        }
    }

    // MARK: - 像素写入

    private func blit(_ pixels: [UInt8], x: Int, y: Int, w: Int, h: Int, fb: UnsafeMutableBufferPointer<UInt8>) {
        guard w > 0, h > 0, let dstBase = fb.baseAddress else { return }
        pixels.withUnsafeBufferPointer { src in
            guard let srcBase = src.baseAddress else { return }
            for row in 0..<h {
                let destination = dstBase + ((y + row) * width + x) * 4
                let source = srcBase + row * w * 4
                destination.update(from: source, count: w * 4)
            }
        }
    }

    private func fill(x: Int, y: Int, w: Int, h: Int, color: VNCRGB, fb: UnsafeMutableBufferPointer<UInt8>) {
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = color.r
            pixels[i + 1] = color.g
            pixels[i + 2] = color.b
        }
        blit(pixels, x: x, y: y, w: w, h: h, fb: fb)
    }

    // MARK: - Raw (0)

    private func decodeRaw(x: Int, y: Int, w: Int, h: Int, reader: inout VNCByteReader,
                           fb: UnsafeMutableBufferPointer<UInt8>) throws {
        let pixelsCount = w * h
        let bytes = try reader.read(pixelsCount * format.bytesPerPixel)
        var pixels = [UInt8](repeating: 255, count: pixelsCount * 4)
        if format == .negotiated {
            for i in 0..<pixelsCount {
                pixels[i * 4] = bytes[i * 4]
                pixels[i * 4 + 1] = bytes[i * 4 + 1]
                pixels[i * 4 + 2] = bytes[i * 4 + 2]
            }
        } else {
            for i in 0..<pixelsCount {
                let start = i * format.bytesPerPixel
                let color = try format.rgba(fromPixelBytes: Array(bytes[start..<(start + format.bytesPerPixel)]))
                pixels[i * 4] = color.r
                pixels[i * 4 + 1] = color.g
                pixels[i * 4 + 2] = color.b
            }
        }
        blit(pixels, x: x, y: y, w: w, h: h, fb: fb)
    }

    // MARK: - CopyRect (1)

    private func decodeCopyRect(x: Int, y: Int, w: Int, h: Int, reader: inout VNCByteReader,
                                fb: UnsafeMutableBufferPointer<UInt8>) throws {
        let sourceX = try reader.readUInt16()
        let sourceY = try reader.readUInt16()
        guard sourceX + w <= width, sourceY + h <= height else { throw DesktopError.invalidFrame }
        guard let base = fb.baseAddress else { throw DesktopError.invalidFrame }
        // 先完整快照源区域，再写目标，保证重叠复制仍使用同一帧的旧像素。
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        for row in 0..<h {
            let source = base + ((sourceY + row) * width + sourceX) * 4
            pixels.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.advanced(by: row * w * 4).update(from: source, count: w * 4)
            }
        }
        blit(pixels, x: x, y: y, w: w, h: h, fb: fb)
    }

    // MARK: - Hextile (5)

    private func decodeHextile(x: Int, y: Int, w: Int, h: Int, reader: inout VNCByteReader,
                               fb: UnsafeMutableBufferPointer<UInt8>) throws {
        var background: VNCRGB?
        var foreground: VNCRGB?
        var tileY = 0
        while tileY < h {
            let tileHeight = min(16, h - tileY)
            var tileX = 0
            while tileX < w {
                let tileWidth = min(16, w - tileX)
                let mask = try reader.readByte()
                if mask & 0x01 != 0 {
                    let bytes = try reader.read(tileWidth * tileHeight * format.bytesPerPixel)
                    var pixels = [UInt8](repeating: 255, count: tileWidth * tileHeight * 4)
                    if format == .negotiated {
                        for i in 0..<(tileWidth * tileHeight) {
                            pixels[i * 4] = bytes[i * 4]
                            pixels[i * 4 + 1] = bytes[i * 4 + 1]
                            pixels[i * 4 + 2] = bytes[i * 4 + 2]
                        }
                    } else {
                        for i in 0..<(tileWidth * tileHeight) {
                            let start = i * format.bytesPerPixel
                            let color = try format.rgba(fromPixelBytes: Array(bytes[start..<(start + format.bytesPerPixel)]))
                            pixels[i * 4] = color.r
                            pixels[i * 4 + 1] = color.g
                            pixels[i * 4 + 2] = color.b
                        }
                    }
                    blit(pixels, x: x + tileX, y: y + tileY, w: tileWidth, h: tileHeight, fb: fb)
                    background = nil
                    foreground = nil
                    tileX += tileWidth
                    continue
                }
                if mask & 0x02 != 0 {
                    background = try format.readPixel(from: &reader)
                }
                guard let tileBackground = background else { throw DesktopError.invalidFrame }
                if mask & 0x04 != 0 {
                    guard mask & 0x10 == 0 else { throw DesktopError.invalidFrame }
                    foreground = try format.readPixel(from: &reader)
                }
                var pixels = [UInt8](repeating: 255, count: tileWidth * tileHeight * 4)
                for i in stride(from: 0, to: pixels.count, by: 4) {
                    pixels[i] = tileBackground.r
                    pixels[i + 1] = tileBackground.g
                    pixels[i + 2] = tileBackground.b
                }
                let anySubrects = mask & 0x08 != 0
                let colouredSubrects = mask & 0x10 != 0
                if anySubrects {
                    let count = Int(try reader.readByte())
                    for _ in 0..<count {
                        let color: VNCRGB
                        if colouredSubrects {
                            color = try format.readPixel(from: &reader)
                        } else {
                            guard let tileForeground = foreground else { throw DesktopError.invalidFrame }
                            color = tileForeground
                        }
                        let position = try reader.readByte()
                        let size = try reader.readByte()
                        let subX = Int(position >> 4)
                        let subY = Int(position & 0x0f)
                        let subW = Int(size >> 4) + 1
                        let subH = Int(size & 0x0f) + 1
                        guard subX + subW <= tileWidth, subY + subH <= tileHeight else {
                            throw DesktopError.invalidFrame
                        }
                        for row in 0..<subH {
                            let base = ((subY + row) * tileWidth + subX) * 4
                            for column in 0..<subW {
                                let offset = base + column * 4
                                pixels[offset] = color.r
                                pixels[offset + 1] = color.g
                                pixels[offset + 2] = color.b
                            }
                        }
                    }
                }
                if colouredSubrects { foreground = nil }
                blit(pixels, x: x + tileX, y: y + tileY, w: tileWidth, h: tileHeight, fb: fb)
                tileX += tileWidth
            }
            tileY += tileHeight
        }
    }

    // MARK: - ZRLE (16)

    private func readRunLength(reader: inout VNCByteReader, remaining: Int) throws -> Int {
        var length = 1
        while true {
            let byte = Int(try reader.readByte())
            length += byte
            guard length <= remaining else { throw DesktopError.invalidFrame }
            if byte != 255 { return length }
        }
    }

    private func decodeZRLE(x: Int, y: Int, w: Int, h: Int, reader: inout VNCByteReader,
                            fb: UnsafeMutableBufferPointer<UInt8>) throws {
        let compressedLength = try reader.readUInt32()
        guard compressedLength > 0, compressedLength <= 64 * 1024 * 1024 else { throw DesktopError.invalidFrame }
        let compressed = try reader.read(compressedLength)
        let tileColumns = (w + 63) / 64
        let tileRows = (h + 63) / 64
        let maxOutput = 4 * w * h + 385 * tileColumns * tileRows + 16

        let decompressed = try zrleStream.inflate(compressed, maxOutput: maxOutput)
        var tiles = VNCByteReader(bytes: decompressed)

        var tileY = 0
        while tileY < h {
            let tileHeight = min(64, h - tileY)
            var tileX = 0
            while tileX < w {
                let tileWidth = min(64, w - tileX)
                let area = tileWidth * tileHeight
                let subencoding = try tiles.readByte()
                let isRLE = subencoding & 0x80 != 0
                let paletteSize = Int(subencoding & 0x7f)
                var pixels = [UInt8](repeating: 255, count: area * 4)

                func store(_ index: Int, _ color: VNCRGB) {
                    pixels[index * 4] = color.r
                    pixels[index * 4 + 1] = color.g
                    pixels[index * 4 + 2] = color.b
                }

                if !isRLE {
                    if paletteSize == 0 {
                        for i in 0..<area {
                            store(i, try format.readCPixel(from: &tiles))
                        }
                    } else if paletteSize == 1 {
                        let color = try format.readCPixel(from: &tiles)
                        for i in 0..<area { store(i, color) }
                    } else if paletteSize <= 16 {
                        var palette: [VNCRGB] = []
                        palette.reserveCapacity(paletteSize)
                        for _ in 0..<paletteSize { palette.append(try format.readCPixel(from: &tiles)) }
                        let bitsPerPixel = paletteSize > 4 ? 4 : (paletteSize > 2 ? 2 : 1)
                        let mask = (1 << bitsPerPixel) - 1
                        let rowBytes = (tileWidth * bitsPerPixel + 7) / 8
                        for row in 0..<tileHeight {
                            let packed = try tiles.read(rowBytes)
                            for column in 0..<tileWidth {
                                let bitOffset = column * bitsPerPixel
                                let byteIndex = bitOffset / 8
                                let shift = 8 - bitsPerPixel - (bitOffset % 8)
                                let index = (Int(packed[byteIndex]) >> shift) & mask
                                guard index < paletteSize else { throw DesktopError.invalidFrame }
                                store(row * tileWidth + column, palette[index])
                            }
                        }
                    } else {
                        // 17…127 在 ZRLE 中为保留/未使用子编码。
                        throw DesktopError.unsupportedEncoding
                    }
                } else if paletteSize == 0 {
                    var filled = 0
                    while filled < area {
                        let color = try format.readCPixel(from: &tiles)
                        let length = try readRunLength(reader: &tiles, remaining: area - filled)
                        for i in 0..<length { store(filled + i, color) }
                        filled += length
                    }
                } else if paletteSize == 1 {
                    // 129 在 ZRLE 中未使用（129 仅用于 TRLE 的复用调色板）。
                    throw DesktopError.unsupportedEncoding
                } else {
                    var palette: [VNCRGB] = []
                    palette.reserveCapacity(paletteSize)
                    for _ in 0..<paletteSize { palette.append(try format.readCPixel(from: &tiles)) }
                    var filled = 0
                    while filled < area {
                        let indexByte = try tiles.readByte()
                        let index = Int(indexByte & 0x7f)
                        guard index < paletteSize else { throw DesktopError.invalidFrame }
                        let length: Int
                        if indexByte & 0x80 != 0 {
                            length = try readRunLength(reader: &tiles, remaining: area - filled)
                        } else {
                            length = 1
                        }
                        let color = palette[index]
                        for i in 0..<length { store(filled + i, color) }
                        filled += length
                    }
                }
                blit(pixels, x: x + tileX, y: y + tileY, w: tileWidth, h: tileHeight, fb: fb)
                tileX += 64
            }
            tileY += 64
        }
    }

    // MARK: - Tight (7)

    func readCompactLength(reader: inout VNCByteReader) throws -> Int {
        var byte = try reader.readByte()
        var result = Int(byte & 0x7f)
        if byte & 0x80 != 0 {
            byte = try reader.readByte()
            result |= Int(byte & 0x7f) << 7
            if byte & 0x80 != 0 {
                byte = try reader.readByte()
                result |= Int(byte) << 14
            }
        }
        return result
    }

    private func readTightData(reader: inout VNCByteReader, streamID: Int, useZlib: Bool,
                               expected: Int) throws -> [UInt8] {
        guard expected >= 0 else { throw DesktopError.invalidFrame }
        // Tight：过滤后的数据不足 12 字节时不做 zlib 压缩，也没有长度前缀。
        if !useZlib || expected < 12 {
            return try reader.read(expected)
        }
        let length = try readCompactLength(reader: &reader)
        guard length > 0 else { throw DesktopError.invalidFrame }
        let compressed = try reader.read(length)
        let inflated = try tightState.inflate(streamID: streamID, input: compressed, maxOutput: expected + 1)
        guard inflated.count == expected else { throw DesktopError.invalidFrame }
        return inflated
    }

    private func decodeTightGradient(_ data: [UInt8], w: Int, h: Int) throws -> [UInt8] {
        guard data.count == w * h * 3 else { throw DesktopError.invalidFrame }
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        var previousRow = [Int](repeating: 0, count: w * 3)
        var currentRow = [Int](repeating: 0, count: w * 3)
        var pixel = [0, 0, 0]
        for row in 0..<h {
            for column in 0..<w {
                let base = (row * w + column) * 3
                if column == 0 {
                    for c in 0..<3 {
                        let value = (Int(data[base + c]) + previousRow[c]) & 0xff
                        pixel[c] = value
                        currentRow[c] = value
                    }
                } else {
                    for c in 0..<3 {
                        var estimate = previousRow[column * 3 + c] + pixel[c] - previousRow[(column - 1) * 3 + c]
                        if estimate < 0 { estimate = 0 } else if estimate > 255 { estimate = 255 }
                        let value = (Int(data[base + c]) + estimate) & 0xff
                        pixel[c] = value
                        currentRow[column * 3 + c] = value
                    }
                }
                let offset = (row * w + column) * 4
                pixels[offset] = UInt8(pixel[0])
                pixels[offset + 1] = UInt8(pixel[1])
                pixels[offset + 2] = UInt8(pixel[2])
            }
            swap(&previousRow, &currentRow)
        }
        return pixels
    }

    /// 使用 ImageIO 按 EXIF 方向真实旋转/转置像素；仅在方向 2…8 时请求变换。
    private static func applyingEXIFOrientation(_ source: CGImageSource, orientation: Int,
                                                maxEdge: Int) -> CGImage? {
        guard orientation != 1 else { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private func decodeTightJPEG(_ jpeg: [UInt8], w: Int, h: Int) throws -> [UInt8] {
        guard !jpeg.isEmpty, let source = CGImageSourceCreateWithData(Data(jpeg) as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
            throw DesktopError.invalidFrame
        }
        let rawWidth = pixelWidth.int64Value
        let rawHeight = pixelHeight.int64Value
        guard rawWidth > 0, rawHeight > 0 else { throw DesktopError.invalidFrame }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        // EXIF 5…8 交换显示宽高，边界按显示方向判断。
        let swapsDimensions = (5...8).contains(orientation)
        let sourceWidth = swapsDimensions ? rawHeight : rawWidth
        let sourceHeight = swapsDimensions ? rawWidth : rawHeight
        let maxPixels = Int64(maxJPEGSourcePixels)
        let maxEdge = Int64(maxJPEGSourceEdge)
        let ratio = Int64(maxJPEGSourceToTargetRatio)
        guard maxPixels > 0, maxEdge > 0, ratio > 0,
              sourceWidth <= maxEdge, sourceHeight <= maxEdge,
              sourceWidth <= maxPixels / sourceHeight,
              sourceWidth <= Int64(w) * ratio, sourceHeight <= Int64(h) * ratio else {
            throw DesktopError.invalidFrame
        }
        guard let image = Self.applyingEXIFOrientation(source, orientation: orientation, maxEdge: Int(maxEdge)),
              image.width > 0, image.height > 0,
              Int64(image.width) <= maxEdge, Int64(image.height) <= maxEdge,
              Int64(image.width) <= maxPixels / Int64(image.height) else {
            throw DesktopError.invalidFrame
        }
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: bitmapInfo) else { return false }
            context.setBlendMode(.copy)
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { throw DesktopError.invalidFrame }
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }
        return pixels
    }

    private func decodeTightPNG(_ png: [UInt8], w: Int, h: Int) throws -> [UInt8] {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard png.starts(with: signature), let source = CGImageSourceCreateWithData(Data(png) as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
            throw DesktopError.invalidFrame
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let swaps = (5...8).contains(orientation)
        let sourceWidth = swaps ? pixelHeight.int64Value : pixelWidth.int64Value
        let sourceHeight = swaps ? pixelWidth.int64Value : pixelHeight.int64Value
        guard sourceWidth > 0, sourceHeight > 0,
              sourceWidth <= Int64(maxJPEGSourcePixels) / sourceHeight,
              sourceWidth <= Int64(maxJPEGSourceEdge), sourceHeight <= Int64(maxJPEGSourceEdge),
              sourceWidth <= Int64(w) * Int64(maxJPEGSourceToTargetRatio),
              sourceHeight <= Int64(h) * Int64(maxJPEGSourceToTargetRatio),
              let image = Self.applyingEXIFOrientation(source, orientation: orientation, maxEdge: Int(maxJPEGSourceEdge)) else {
            throw DesktopError.invalidFrame
        }
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: bitmapInfo) else { return false }
            context.setBlendMode(.copy)
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { throw DesktopError.invalidFrame }
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }
        return pixels
    }

    private func decodeTight(x: Int, y: Int, w: Int, h: Int, reader: inout VNCByteReader,
                             fb: UnsafeMutableBufferPointer<UInt8>) throws {
        guard format.isTightRGB888 else { throw DesktopError.unsupportedEncoding }
        let control = try reader.readByte()
        for index in 0..<4 where control & (1 << index) != 0 {
            tightState.reset(index)
        }
        let mode = control >> 4
        if mode == 0x08 {
            let color = try format.readTPixel(from: &reader)
            fill(x: x, y: y, w: w, h: h, color: color, fb: fb)
            return
        }
        if mode == 0x09 {
            let length = try readCompactLength(reader: &reader)
            guard length > 0 else { throw DesktopError.invalidFrame }
            let jpeg = try reader.read(length)
            let pixels = try decodeTightJPEG(jpeg, w: w, h: h)
            blit(pixels, x: x, y: y, w: w, h: h, fb: fb)
            return
        }
        if mode == 0x0A {
            // Tight PNG（协商 -260 时为 PNG；兼容旧解码器对 0x0A 作为无 zlib 原始像素的用法）。
            let length = try readCompactLength(reader: &reader)
            let head = try reader.read(min(length, 8))
            let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            if length >= signature.count && head.starts(with: signature) {
                guard length > head.count else { throw DesktopError.invalidFrame }
                let rest = try reader.read(length - head.count)
                let pixels = try decodeTightPNG(head + rest, w: w, h: h)
                blit(pixels, x: x, y: y, w: w, h: h, fb: fb)
                return
            }
            // 非 PNG：退回长度头和已读字节，按无 zlib 原始 TPIXEL 处理。
            var lengthBytes = Data()
            var n = length
            repeat {
                var byte = UInt8(n & 0x7F)
                n >>= 7
                if n > 0 { byte |= 0x80 }
                lengthBytes.append(byte)
            } while n > 0
            reader.pushBack(Array(lengthBytes) + head)
        }

        let streamID: Int
        let explicitFilter: Bool
        let useZlib: Bool
        if mode & 0x08 == 0 {
            streamID = Int(mode & 0x03)
            explicitFilter = mode & 0x04 != 0
            useZlib = true
        } else if mode == 0x0A {
            streamID = 0
            explicitFilter = false
            useZlib = false
        } else if mode == 0x0E {
            streamID = 0
            explicitFilter = true
            useZlib = false
        } else {
            // 包括 PNG（未协商 -260）、JPEG 变体等未知子编码，明确报错而非绘制花屏。
            throw DesktopError.unsupportedEncoding
        }

        var filter: UInt8 = 0
        if explicitFilter {
            filter = try reader.readByte()
            guard filter <= 2 else { throw DesktopError.unsupportedEncoding }
        }

        if filter == 1 {
            let paletteCount = Int(try reader.readByte()) + 1
            var palette: [VNCRGB] = []
            palette.reserveCapacity(paletteCount)
            for _ in 0..<paletteCount {
                palette.append(try format.readTPixel(from: &reader))
            }
            let rowSize = paletteCount <= 2 ? (w + 7) / 8 : w
            let dataSize = rowSize * h
            let data = try readTightData(reader: &reader, streamID: streamID, useZlib: useZlib, expected: dataSize)
            var pixels = [UInt8](repeating: 255, count: w * h * 4)
            if paletteCount <= 2 {
                for row in 0..<h {
                    for column in 0..<w {
                        let bit = (Int(data[row * rowSize + column / 8]) >> (7 - column % 8)) & 1
                        guard bit < paletteCount else { throw DesktopError.invalidFrame }
                        let color = palette[bit]
                        let offset = (row * w + column) * 4
                        pixels[offset] = color.r
                        pixels[offset + 1] = color.g
                        pixels[offset + 2] = color.b
                    }
                }
            } else {
                for i in 0..<(w * h) {
                    let index = Int(data[i])
                    guard index < paletteCount else { throw DesktopError.invalidFrame }
                    let color = palette[index]
                    pixels[i * 4] = color.r
                    pixels[i * 4 + 1] = color.g
                    pixels[i * 4 + 2] = color.b
                }
            }
            blit(pixels, x: x, y: y, w: w, h: h, fb: fb)
            return
        }

        let dataSize = w * h * 3
        let data = try readTightData(reader: &reader, streamID: streamID, useZlib: useZlib, expected: dataSize)
        if filter == 2 {
            let pixels = try decodeTightGradient(data, w: w, h: h)
            blit(pixels, x: x, y: y, w: w, h: h, fb: fb)
            return
        }
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            pixels[i * 4] = data[i * 3]
            pixels[i * 4 + 1] = data[i * 3 + 1]
            pixels[i * 4 + 2] = data[i * 3 + 2]
        }
        blit(pixels, x: x, y: y, w: w, h: h, fb: fb)
    }
}
