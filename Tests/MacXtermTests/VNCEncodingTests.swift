import XCTest
import Foundation
import CoreGraphics
import ImageIO
import Darwin
import zlib
@testable import MacXterm

// 编码向量由独立的 Python zlib 脚本预生成；仅 ZRLE 向量是压缩负载，测试中再补 4 字节长度前缀。
private let vncVectors: [String: String] = [
        "hextile_full": "0e0a141e00c8643200021223ab5408010e211802010203000040faf0e600708001090807ee060504ee030201ee",
        "hextile_raw_then_carry": "01000000ee010000ee020000ee030000ee040000ee050000ee060000ee070000ee080000ee090000ee0a0000ee0b0000ee0c0000ee0d0000ee0e0000ee0f0000ee00",
        "hextile_bad_subrect": "0e0102030004050600013010",
        "hextile_fg_and_coloured": "1e0102030004050600",
        "zrle_solid": "789c63e451b2000000a80068",
        "zrle_raw": "789c63606462166562d16462b56562633461113561d53461b335610700124701f9",
        "zrle_plain_rle": "789c6b60646266d330b2f9af73e2d29dffaa00213705e8",
        "zrle_packed2": "789c63e212913b71e94ea8c3aa05a10e001ef30529",
        "zrle_packed4": "789c63f9cfc0c000c6ffff33484b336cdcd80024015611074e",
        "zrle_packed16": "789c013d00c2ff1000f00010e02520d04a30c06f40b09450a0b96090de70800380702890604da05072b04097c030bcd020e1e01006f0002b01234560345678906789abc01c081a1f",
        "zrle_palette_rle": "789c6be66260601001623986c67f4dff751ab4011db40497",
        "zrle_boundaries": "789c63e4165364d4317762f48d4866ccaf6a050012fa0362",
        "zrle_persistent_chunk1": "789c628c8a8e01000000ffff",
        "zrle_persistent_chunk2": "628c8d8b07000000ffff",
        "zrle_independent_chunk1": "789c638c8a8e010002280113",
        "zrle_independent_chunk2": "789c638c8d8b0700023a011c",
        "zrle_truncated_tile": "789c636064620600000e0007",
        "zrle_rle_overrun": "789c6b606462feff1f0006190285",
        "zrle_reserved_subencoding": "789c13040000120012",
        "tight_fill": "80090807",
        "tight_copy_compressed": "009d03789c0dcc11c22d211400e0833f06c1c5300c078270f0e060100c8607c381201c3c7831082e86610b086609b384f7be057c0020e04f8130f071a010b40713614be00aec0c58e1e8e0279c0fc41708e49f9042c98f91ca498dd278b945e992dc8b44964795becb73caf8487a65022d84fe28ad8cd64e1bd49bd72eea3d692cfa60edab3ebb8e53d3a3d3ab2fb01f6195b2da58e3ec86d679bb478bc91ec57ab667b5b15b9a363df67a6d015402b542637073e810778f18f148e80b9e8cb122754c13af07cb8b37042d82516133c1b9b063401f8e187c0a67099103d5907ab866284fb8dfc04046d0a6c819da1d21d2e1c9473a13c542c4942a5d9dcaa4fb217ee90b7913d9a9bc9b8c2e1f98bdcf67cc31652a3971be6a2e3ddf33f393bf6faec04ef0ae180d1f8e3df2e939c6ff2fa7c21773a97c77e6c9df87ebcb3f68bb68a8da619a77edc4167da3d8526a576985db5d1bf7f69dad3eedf7b60e03c538d4f0669c6e441ce4478ae34aa39471f3e03abe7dd4397ecfe8ef18b00eb1bc5aa759d12dc295fcbae22a69dd6531af6f5db5afdf5cfd59e35df31f0189fa81",
        "tight_copy_stream_chunk1": "789c0ccc11c22d211400e0833f06c1c5300c078270f0e060100c8607c381201c3c7831082e86610b086609b384f7be057c0020e04f8130f071a010b40713614be00aec0c58e1e8e0279c0fc41708e49f9042c98f91ca498dd278b945e992dc8b44964795becb73caf8487a65022d84fe28ad8cd64e1bd49bd72eea3d692cfa60edab3ebb8e53d3a3d3ab2fb01f6195b2da58e3ec86d679bb478bc91ec57ab667b5b15b9a363df67a6d015402b542637073e810778f18f148e80b9e8cb122754c13af07cb8b37042d82516133c1b9b063401f8e187c0a67099103d5907ab866284fb8dfc04046d0a6c819da1d21d2e1c9473a13c542c4942a5d9dcaa4fb217ee90b7913d9a9bc9b8c2e1f98bdcf67cc31652a3971be6a2e3ddf33f393bf6faec04ef0ae180d1f8e3df2e939c6ff2fa7c21773a97c77e6c9df87ebcb3f68bb68a8da619a77edc4167da3d8526a576985db5d1bf7f69dad3eedf7b60e03c538d4f0669c6e441ce4478ae34aa39471f3e03abe7dd4397ecfe8ef18b00eb1bc5aa759d12dc295fcbae22a69dd6531af6f5db5afdf5cfd59e35df31f000000ffff",
        "tight_persistent_chunk2": "04c14b4e103118006013138d461ddfa220152a880816042982504140b4e8202008083f20080852a5be5fa3d1a4899b39401773841e61163dc02cbb9c03743147a8df17c2812a1c2ec389229ccb439d09380bad69e84c42af080cc2581c1eb33043c2220a6b51d80efe60e58f96fe54e16b728f8c6fce7c7beabb13df2ffc30f887b19f647e8ef865e43722bf1bdca1ca1d2fddd9c2d5e6aed1b8eb99eb481d4ddca070a3e0266237cddc0271abc86d454e047ba4b2274b7ba1b0f5b96d32b62db35da9ed4bec90b0e360e3d8ce32bb44ec3ab23b91dd0fe65865ce94e652611a72d3620cc94c4f6a061233220c0733159b79665688d944662f321f828e2a7dbed4970b7d35d7378cbe95e93ba9be97e807423f01fd2cd62f987e49f46ba4df45fa7350a72b75b154570a752d57378dba9da9bba9ba9fa847423d05f53c56c0d42ba2de20f53e52df823c57c9ba52e242b6e6b2d3c8de4cb2548e25f2b19033201763b9c6e436916f91fc14c99f016a2a40253417d09e43b781fe0c86537898c0a4803980e5183618ec129008be46f03bf0da8a3796fc7ac13b724e0d1fccf868ca27123e2df802f0d5986f312e08ff88f88f88ff0db4bea24d256d2b68574efb0c1dcae8784ae384ce0aba04743da63b8cee13fa05d15f1155013754b8a5c4a4c03d391e307824c33cc553099e177805f0668cf718fe40f07784ff44f8df7f000000ffff",
        "tight_reset_rect": "01ea01789c05c1a1aa04211400d00706c3f60db6dbc73c51b19b2c169360b45fac4661b2534cd3178b61b3fb07829ff3ce21f40fe84bd0b7a390e851e939a85a5413f602f6160c1c3b123b2b5383e9c52ce16fe020f8e1f899b8aa5c0f6e17f74402c843c8d34995a4aed20ee9978cc41c604e6194333a195b8d1f262e83249c109408da059b82af218e802b64820a500bb40e7dc2581107e68517291a8a15c5bb1253c15af228d72a3769169a172dba86a9e5daaed1eed51ed23df4283aba9e53bf6abf477f56ff901961a298d9cd2bcdbbce67cccf9a5fb2117616fb72fb4efba9fb33f677eddf3feeab7771",
        "tight_copy_small": "00010203040506070809",
        "tight_palette_mono": "500101ff00000000ff0f789c0b0d58b522140d030063ec09d4",
        "tight_palette_indexed": "600102050a0f646e78c8d2dc17789c63606462802018cdc804176264c0220b0005160033",
        "tight_palette_small": "500101ff00000000ffb0",
        "tight_gradient": "700245789c33128952659755159555559655359455b59755f595558d96e516976540019c0c0caa400a559c938941550dcc421207ab0412a1c8e250ed70001647170402009ce2066d",
        "tight_gradient_small": "70020a141e323c46",
        "tight_nozlib_copy": "a00102030405060708090a0b0c",
        "tight_unsupported_mode": "b0010203",
        "tight_bad_filter": "4003"
]

private typealias VNCTestRGB = (UInt8, UInt8, UInt8)

private func vncHexNibble(_ ascii: UInt8) -> UInt8 {
    switch ascii {
    case 48...57: return ascii - 48
    case 97...102: return ascii - 87
    case 65...70: return ascii - 55
    default: preconditionFailure("invalid hex digit")
    }
}

private func vncHex(_ text: String) -> [UInt8] {
    let cleaned = Array(text.utf8.filter { $0 != 32 && $0 != 10 && $0 != 9 && $0 != 13 })
    precondition(cleaned.count % 2 == 0, "odd hex length")
    var result: [UInt8] = []
    result.reserveCapacity(cleaned.count / 2)
    var index = 0
    while index < cleaned.count {
        result.append((vncHexNibble(cleaned[index]) << 4) | vncHexNibble(cleaned[index + 1]))
        index += 2
    }
    return result
}

private func vncVec(_ name: String) -> [UInt8] {
    guard let text = vncVectors[name] else { preconditionFailure("missing vector \(name)") }
    return vncHex(text)
}

private func vncZRLEWire(_ compressed: [UInt8]) -> [UInt8] {
    let count = compressed.count
    return [UInt8((count >> 24) & 0xff), UInt8((count >> 16) & 0xff),
            UInt8((count >> 8) & 0xff), UInt8(count & 0xff)] + compressed
}

private func vncBE16(_ value: Int) -> [UInt8] {
    [UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
}

private func vncBE32(_ value: Int) -> [UInt8] {
    [UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
     UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
}

/// Tight 压缩长度前缀：1–3 字节，每字节低 7 位数据，最高位表示后续还有字节。
private func vncCompactLength(_ value: Int) -> [UInt8] {
    let first = value & 0x7f
    if value <= 0x7f { return [UInt8(first)] }
    let second = (value >> 7) & 0x7f
    if value <= 0x3fff { return [UInt8(first | 0x80), UInt8(second)] }
    return [UInt8(first | 0x80), UInt8(second | 0x80), UInt8((value >> 14) & 0xff)]
}

private func vncDeflateForTest(_ input: [UInt8], level: Int32 = 6, windowBits: Int32) -> [UInt8] {
    var stream = z_stream()
    let initStatus = deflateInit2_(&stream, level, Z_DEFLATED, windowBits, 8, Z_DEFAULT_STRATEGY,
                                   ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    precondition(initStatus == Z_OK, "cannot initialize deflate")
    defer { deflateEnd(&stream) }
    var output: [UInt8] = []
    var status: Int32 = Z_OK
    input.withUnsafeBufferPointer { inputBuffer in
        stream.next_in = UnsafeMutablePointer(mutating: inputBuffer.baseAddress)
        stream.avail_in = uInt(input.count)
        while true {
            var chunk = [UInt8](repeating: 0, count: 4096)
            chunk.withUnsafeMutableBufferPointer { outBuffer in
                stream.next_out = outBuffer.baseAddress
                stream.avail_out = uInt(outBuffer.count)
                status = zlib.deflate(&stream, Z_SYNC_FLUSH)
                let produced = outBuffer.count - Int(stream.avail_out)
                output.append(contentsOf: outBuffer[..<produced])
            }
            if status != Z_OK || stream.avail_out > 0 { break }
        }
    }
    precondition(status == Z_OK && stream.avail_in == 0, "sync flush failed")
    return output
}

private struct VNCTestCanvas {
    let width: Int
    let height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
    }

    mutating func set(x: Int, y: Int, _ color: VNCTestRGB) {
        let offset = (y * width + x) * 4
        pixels[offset] = color.0
        pixels[offset + 1] = color.1
        pixels[offset + 2] = color.2
        pixels[offset + 3] = 255
    }

    mutating func fill(x: Int, y: Int, w: Int, h: Int, _ color: VNCTestRGB) {
        for row in y..<(y + h) {
            for column in x..<(x + w) { set(x: column, y: row, color) }
        }
    }

    mutating func copyRect(x: Int, y: Int, w: Int, h: Int, fromX: Int, fromY: Int) {
        var snapshot: [UInt8] = []
        snapshot.reserveCapacity(w * h * 4)
        for row in 0..<h {
            let source = ((fromY + row) * width + fromX) * 4
            snapshot.append(contentsOf: pixels[source..<(source + w * 4)])
        }
        for row in 0..<h {
            let destination = ((y + row) * width + x) * 4
            let source = row * w * 4
            pixels.replaceSubrange(destination..<(destination + w * 4),
                                   with: snapshot[source..<(source + w * 4)])
        }
    }

    func pixel(x: Int, y: Int) -> [UInt8] {
        let offset = (y * width + x) * 4
        return Array(pixels[offset..<(offset + 4)])
    }

    var data: Data { Data(pixels) }
}

private func vncDecode(_ decoder: VNCEncodingDecoder, _ bytes: [UInt8], encoding: Int32,
                       x: Int = 0, y: Int = 0, w: Int, h: Int, fb: inout Data) throws {
    var reader = VNCByteReader(bytes: bytes)
    try decoder.decodeRectangle(x: x, y: y, width: w, height: h, encoding: encoding,
                                reader: &reader, framebuffer: &fb)
}

private func vncAssertDesktopError<T>(_ expression: @autoclosure () throws -> T, _ expected: DesktopError,
                                      file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertThrowsError(try expression(), file: file, line: line) { error in
        XCTAssertEqual(error as? DesktopError, expected, "unexpected error: \(error)", file: file, line: line)
    }
}

/// 生成 2×2 象限测试 JPEG：左上红、右上绿、左下蓝、右下黄。JPEG 有损，只用于容差断言。
private func vncMakeTestJPEG(width: Int, height: Int, orientation: Int? = nil) -> [UInt8] {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let color: VNCTestRGB
            if y < height / 2 {
                color = x < width / 2 ? (255, 0, 0) : (0, 255, 0)
            } else {
                color = x < width / 2 ? (0, 0, 255) : (255, 255, 0)
            }
            let offset = (y * width + x) * 4
            pixels[offset] = color.0
            pixels[offset + 1] = color.1
            pixels[offset + 2] = color.2
        }
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
        preconditionFailure("cannot build JPEG fixture image")
    }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else {
        preconditionFailure("cannot create JPEG destination")
    }
    var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 1.0]
    if let orientation { properties[kCGImagePropertyOrientation] = orientation }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    precondition(CGImageDestinationFinalize(destination), "cannot encode JPEG fixture")
    return [UInt8](output as Data)
}

private func vncMakeTestPNG(width: Int, height: Int) -> [UInt8] {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    let colors: [VNCTestRGB] = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0)]
    for y in 0..<height {
        for x in 0..<width {
            let c = colors[(y * width + x) % colors.count]
            let i = (y * width + x) * 4
            pixels[i] = c.0; pixels[i + 1] = c.1; pixels[i + 2] = c.2
        }
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
        preconditionFailure("cannot build PNG fixture image")
    }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else {
        preconditionFailure("cannot create PNG destination")
    }
    CGImageDestinationAddImage(destination, image, nil)
    precondition(CGImageDestinationFinalize(destination), "cannot encode PNG fixture")
    return [UInt8](output as Data)
}

private func vncServerInit(width: Int, height: Int, name: String = "VNC") -> [UInt8] {
    var bytes = Array("RFB 003.008\n".utf8)
    bytes += [1, 1]                 // security-types: count=1, type=None(1)
    bytes += [0, 0, 0, 0]           // SecurityResult OK
    bytes += vncBE16(width) + vncBE16(height)
    bytes += [UInt8](repeating: 0, count: 16)
    let nameBytes = Array(name.utf8)
    bytes += vncBE32(nameBytes.count) + nameBytes
    return bytes
}

private func vncFramebufferUpdate(_ rects: [[UInt8]]) -> [UInt8] {
    var bytes: [UInt8] = [0, 0] + vncBE16(rects.count)
    for rect in rects { bytes += rect }
    return bytes
}

private func vncRect(x: Int, y: Int, w: Int, h: Int, encoding: Int32, payload: [UInt8]) -> [UInt8] {
    vncBE16(x) + vncBE16(y) + vncBE16(w) + vncBE16(h) + vncBE32(Int(encoding)) + payload
}

/// 本地回环 RFB 3.8 服务器夹具：先完成握手并读取客户端的 PixelFormat/SetEncodings，
/// 之后每个 FramebufferUpdateRequest 回一帧脚本化的更新，同时记录客户端输入消息。
private final class VNCLoopbackServer: @unchecked Sendable {
    let width: Int
    let height: Int
    let port: UInt16
    private let listener: Int32
    private let updates: [[UInt8]]
    private let acceptCount: Int
    private let fragmentSize: Int
    private let fragmentDelayMicroseconds: UInt32
    private let closeAfterResponses: Int?
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var failureText: String?
    private var pixelFormatBytes: [UInt8] = []
    private var setEncodingsBytes: [UInt8] = []
    private var inputBytesStorage: [UInt8] = []
    private var requestsStorage: [[UInt8]] = []
    private var nextUpdate = 0
    private var responsesSent = 0

    init(width: Int, height: Int, updates: [[UInt8]], acceptCount: Int = 1,
         fragmentSize: Int = 0, fragmentDelayMicroseconds: UInt32 = 0,
         closeAfterResponses: Int? = nil) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DesktopError.closed }
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ready = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 1) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard ready else {
            Darwin.close(fd)
            throw DesktopError.closed
        }
        self.listener = fd
        self.port = UInt16(bigEndian: address.sin_port)
        self.width = width
        self.height = height
        self.updates = updates
        self.acceptCount = max(1, acceptCount)
        self.fragmentSize = max(0, fragmentSize)
        self.fragmentDelayMicroseconds = fragmentDelayMicroseconds
        self.closeAfterResponses = closeAfterResponses
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { group.leave() }
            self.run()
        }
    }

    deinit { Darwin.close(listener) }

    var failure: String? {
        lock.lock(); defer { lock.unlock() }
        return failureText
    }
    var pixelFormat: [UInt8] {
        lock.lock(); defer { lock.unlock() }
        return pixelFormatBytes
    }
    var setEncodings: [UInt8] {
        lock.lock(); defer { lock.unlock() }
        return setEncodingsBytes
    }
    var inputBytes: [UInt8] {
        lock.lock(); defer { lock.unlock() }
        return inputBytesStorage
    }
    var requests: [[UInt8]] {
        lock.lock(); defer { lock.unlock() }
        return requestsStorage
    }

    func wait() {
        if group.wait(timeout: .now() + 10) == .timedOut {
            XCTFail("VNC 回环服务器退出超时：port=\(port)，requests=\(requests.count)，failure=\(failure ?? "无")")
        }
    }

    func makeClient() throws -> VNCClient {
        guard let record = BookmarkTemplate.record(for: .vnc, host: "127.0.0.1", port: port, user: nil) else {
            throw DesktopError.invalidBookmark
        }
        return try VNCClient(endpoint: DesktopEndpoint(bookmark: record), allowUnencryptedNone: true)
    }

    private func setFailure(_ text: String) {
        lock.lock()
        if failureText == nil { failureText = text }
        lock.unlock()
    }

    private func recordPixelFormat(_ bytes: [UInt8]) {
        lock.lock(); pixelFormatBytes = bytes; lock.unlock()
    }

    private func recordSetEncodings(_ bytes: [UInt8]) {
        lock.lock(); setEncodingsBytes = bytes; lock.unlock()
    }

    private func recordInput(_ bytes: [UInt8]) {
        lock.lock(); inputBytesStorage += bytes; lock.unlock()
    }

    private func recordRequest(_ bytes: [UInt8]) {
        lock.lock(); requestsStorage.append(bytes); lock.unlock()
    }

    private func sendAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        if fragmentSize > 0 {
            var offset = 0
            while offset < bytes.count {
                let end = min(offset + fragmentSize, bytes.count)
                if fragmentDelayMicroseconds > 0 { usleep(fragmentDelayMicroseconds) }
                guard sendRaw(fd, Array(bytes[offset..<end])) else { return false }
                offset = end
            }
            return true
        }
        return sendRaw(fd, bytes)
    }

    private func sendRaw(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        let sent = bytes.withUnsafeBytes { raw -> Int in
            var offset = 0
            while offset < raw.count {
                let result = send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                if result > 0 { offset += result; continue }
                if result < 0 && errno == EINTR { continue }
                return -1
            }
            return offset
        }
        if sent != bytes.count {
            setFailure("send failed errno=\(errno)")
            return false
        }
        return true
    }

    private func recvExact(_ fd: Int32, _ count: Int) -> [UInt8]? {
        if count == 0 { return [] }
        var bytes = [UInt8](repeating: 0, count: count)
        var received = 0
        while received < count {
            let amount = bytes.withUnsafeMutableBytes { raw -> Int in
                recv(fd, raw.baseAddress!.advanced(by: received), count - received, 0)
            }
            if amount > 0 { received += amount; continue }
            if amount == 0 { return nil }
            if errno == EINTR { continue }
            setFailure("recv failed errno=\(errno)")
            return nil
        }
        return bytes
    }

    private func nextScriptedUpdate() -> [UInt8]? {
        lock.lock(); defer { lock.unlock() }
        guard nextUpdate < updates.count else { return nil }
        let update = updates[nextUpdate]
        nextUpdate += 1
        return update
    }

    private func shouldClosePeer() -> Bool {
        lock.lock(); defer { lock.unlock() }
        responsesSent += 1
        return closeAfterResponses == responsesSent
    }

    private func run() {
        for connection in 0..<acceptCount {
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, connection == 0 ? 5000 : 3000) == 1 else {
                if connection == 0 { setFailure("accept poll failed") }
                break
            }
            let peer = accept(listener, nil, nil)
            guard peer >= 0 else {
                setFailure("accept failed errno=\(errno)")
                return
            }
            serve(peer)
            Darwin.close(peer)
        }
    }

    private func serve(_ peer: Int32) {
        var noSigPipe: Int32 = 1
        setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        guard sendAll(peer, vncServerInit(width: width, height: height)) else { return }
        // 客户端在收到 ServerInit 前已发送协议版本（12 字节）与安全类型（1 字节）。
        guard let hello = recvExact(peer, 13) else {
            if failure == nil { setFailure("client closed during handshake") }
            return
        }
        guard hello[12] == 1 else { setFailure("unexpected security type \(hello[12])"); return }
        guard let format = recvExact(peer, 20) else {
            if failure == nil { setFailure("missing pixel format") }
            return
        }
        recordPixelFormat(format)
        guard let header = recvExact(peer, 4), header[0] == 2 else {
            if failure == nil { setFailure("missing SetEncodings") }
            return
        }
        let count = (Int(header[2]) << 8) | Int(header[3])
        guard let payload = recvExact(peer, count * 4) else {
            if failure == nil { setFailure("truncated SetEncodings") }
            return
        }
        recordSetEncodings(header + payload)

        while true {
            guard let first = recvExact(peer, 1) else { break }
            switch first[0] {
            case 3:
                guard let rest = recvExact(peer, 9) else {
                    if failure == nil { setFailure("truncated FramebufferUpdateRequest") }
                    return
                }
                recordRequest(first + rest)
                if let update = nextScriptedUpdate() {
                    guard sendAll(peer, update) else { return }
                    if shouldClosePeer() { return }
                }
            case 4:
                guard let rest = recvExact(peer, 7) else {
                    if failure == nil { setFailure("truncated KeyEvent") }
                    return
                }
                recordInput(first + rest)
            case 5:
                guard let rest = recvExact(peer, 5) else {
                    if failure == nil { setFailure("truncated PointerEvent") }
                    return
                }
                recordInput(first + rest)
            default:
                setFailure("unexpected client message type \(first[0])")
                return
            }
        }
    }
}

/// TLS-first RFB 回环夹具：TLS 从 RFB 第 0 字节开始，VNCAuth 后按极小分片慢速投递帧。
private final class VNCTLSLoopbackServer: @unchecked Sendable {
    private(set) var port: UInt16 = 0
    let anchorDER: Data
    private let dir: String
    private let process: Process
    private let group = DispatchGroup()

    struct Connection: Decodable {
        let securityType: Int
        let authBytes: Int
        let pixelFormat: String
        let frameRequests: Int
        let sentUpdates: Int
        let tls: String
    }

    init(updates: [[UInt8]], chunkSize: Int = 5, chunkDelayMs: Double = 0.5) throws {
        dir = NSTemporaryDirectory() + "MacXtermVNCTLS-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let openssl = { (args: [String]) throws -> Void in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            p.arguments = args
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw DesktopError.tlsFailed }
        }
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", dir + "/server.key",
                     "-out", dir + "/server.pem", "-days", "1", "-subj", "/CN=tls-vnc",
                     "-addext", "basicConstraints=critical,CA:TRUE",
                     "-addext", "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign",
                     "-addext", "extendedKeyUsage=serverAuth",
                     "-addext", "subjectAltName=IP:127.0.0.1,DNS:localhost"])
        try openssl(["x509", "-in", dir + "/server.pem", "-outform", "DER", "-out", dir + "/server.der"])
        anchorDER = try Data(contentsOf: URL(fileURLWithPath: dir + "/server.der"))
        let hexList = updates.map { $0.map { String(format: "%02x", $0) }.joined() }
        try JSONSerialization.data(withJSONObject: hexList)
            .write(to: URL(fileURLWithPath: dir + "/updates.json"))

        let script = dir + "/tls_vnc_fixture.py"
        try """
        import itertools, json, socket, ssl, sys, time
        from pathlib import Path

        _port, cert, key, folder = sys.argv[1], sys.argv[2], sys.argv[3], Path(sys.argv[4])
        chunk, delay = int(sys.argv[5]), float(sys.argv[6])
        updates = json.loads((folder / 'updates.json').read_text())
        updates = [bytes.fromhex(item) for item in updates]
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(cert, key)
        srv = socket.socket()
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(('127.0.0.1', 0))
        srv.listen(4)
        (folder / 'ready').write_text(str(srv.getsockname()[1]))

        def read_exact(conn, n):
            out = b''
            while len(out) < n:
                part = conn.recv(n - len(out))
                if not part:
                    raise EOFError()
                out += part
            return out

        for index in itertools.count():
            raw, _ = srv.accept()
            rec = {'securityType': -1, 'authBytes': -1, 'pixelFormat': '',
                   'frameRequests': 0, 'sentUpdates': 0, 'tls': 'not-attempted'}
            try:
                with ctx.wrap_socket(raw, server_side=True) as conn:
                    conn.settimeout(8)
                    rec['tls'] = 'ok'
                    conn.sendall(b'RFB 003.008\\n')
                    assert read_exact(conn, 12).startswith(b'RFB 003.')
                    conn.sendall(bytes([1, 2]))
                    rec['securityType'] = read_exact(conn, 1)[0]
                    conn.sendall(bytes(range(1, 17)))
                    rec['authBytes'] = len(read_exact(conn, 16))
                    conn.sendall(b'\\x00\\x00\\x00\\x00')
                    conn.sendall(b'\\x00\\x04\\x00\\x04' + bytes(16) + b'\\x00\\x00\\x00\\x07TLS-VNC')
                    rec['pixelFormat'] = read_exact(conn, 20).hex()
                    hdr = read_exact(conn, 4)
                    assert hdr[0] == 2
                    read_exact(conn, ((hdr[2] << 8) | hdr[3]) * 4)
                    while True:
                        req = read_exact(conn, 10)
                        if req[0] != 3:
                            break
                        rec['frameRequests'] += 1
                        if updates:
                            data = updates[min(rec['frameRequests'] - 1, len(updates) - 1)]
                            for off in range(0, len(data), chunk):
                                conn.sendall(data[off:off + chunk])
                                time.sleep(delay)
                            rec['sentUpdates'] += 1
            except Exception as exc:
                if rec['tls'] != 'ok':
                    rec['tls'] = type(exc).__name__
            (folder / ('conn-%d.json' % index)).write_text(json.dumps(rec))
        """.write(toFile: script, atomically: true, encoding: .utf8)

        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script, "0", dir + "/server.pem", dir + "/server.key",
                             dir, String(chunkSize), String(chunkDelayMs)]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let logPath = dir + "/server.log"
        FileManager.default.createFile(atPath: logPath, contents: nil)
        process.standardError = FileHandle(forWritingAtPath: logPath)
        let waitGroup = group
        waitGroup.enter()
        process.terminationHandler = { _ in waitGroup.leave() }
        do {
            try process.run()
        } catch {
            waitGroup.leave()
            throw error
        }
        let ready = URL(fileURLWithPath: dir).appendingPathComponent("ready")
        let deadline = ContinuousClock.now + .seconds(10)
        var readyPort: UInt16?
        while readyPort == nil {
            if let text = try? String(contentsOf: ready, encoding: .utf8),
               let value = UInt16(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                readyPort = value
                break
            }
            guard ContinuousClock.now < deadline, process.isRunning else {
                process.terminate()
                throw DesktopError.timeout
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard let readyPort else {
            process.terminate()
            throw DesktopError.timeout
        }
        port = readyPort
    }

    deinit {
        if process.isRunning { process.terminate() }
        if group.wait(timeout: .now() + 5) == .timedOut {
            let log = (try? String(contentsOfFile: dir + "/server.log", encoding: .utf8)) ?? ""
            XCTFail("VNC TLS 服务器退出超时：pid=\(process.processIdentifier)，port=\(port)，running=\(process.isRunning)，日志：\(log.suffix(1024))")
        }
        try? FileManager.default.removeItem(atPath: dir)
    }

    func connection(_ index: Int, timeout: TimeInterval = 6) -> Connection? {
        let url = URL(fileURLWithPath: dir).appendingPathComponent("conn-\(index).json")
        let deadline = ContinuousClock.now + .seconds(timeout)
        while true {
            if let data = try? Data(contentsOf: url),
               let record = try? JSONDecoder().decode(Connection.self, from: data) {
                return record
            }
            if ContinuousClock.now >= deadline { return nil }
            Thread.sleep(forTimeInterval: 0.03)
        }
    }

    func makeClient(anchorDER: Data? = nil) throws -> VNCClient {
        guard let record = BookmarkTemplate.record(for: .vnc, host: "127.0.0.1", port: port, user: nil) else {
            throw DesktopError.invalidBookmark
        }
        return try VNCClient(endpoint: DesktopEndpoint(bookmark: record), trustedRootDER: anchorDER) { "secret12" }
    }
}

final class VNCEncodingTests: XCTestCase {
    func testInputQueuePreservesClicksKeysAndWheelWhileCoalescingMotion() {
        final class Trace: @unchecked Sendable {
            let lock = NSLock()
            var events: [MXVNCInputQueue.Event] = []
            var onMain = false
        }
        let trace = Trace()
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let input = MXVNCInputQueue { event in
            trace.lock.withLock {
                trace.events.append(event)
                trace.onMain = trace.onMain || Thread.isMainThread
            }
            if event == .key(42, true) {
                started.signal()
                _ = resume.wait(timeout: .now() + 5)
            }
            if event == .key(42, false) { done.signal() }
        }
        input.enqueue(.key(42, true))
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        input.enqueue(.pointer(1, 1, 1, moving: false))
        input.enqueue(.pointer(2, 2, 1, moving: true))
        input.enqueue(.pointer(3, 3, 1, moving: true))
        input.enqueue(.pointer(4, 4, 0, moving: false))
        input.enqueue(.wheel(0, 1))
        input.enqueue(.key(42, false))
        resume.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        let (events, onMain) = trace.lock.withLock { (trace.events, trace.onMain) }
        XCTAssertFalse(onMain)
        XCTAssertEqual(events, [.key(42, true), .pointer(1, 1, 1, moving: false),
                                .pointer(3, 3, 1, moving: true), .pointer(4, 4, 0, moving: false),
                                .wheel(0, 1), .key(42, false)])
    }

    // MARK: - 协商、像素格式与滚轮纯映射

    func testSetEncodingsPreferenceOrderAndPixelFormatRules() {
        XCTAssertEqual(VNCEncodingID.preferred, [7, -260, 16, 5, 1, 0])
        XCTAssertEqual(VNCEncodingID.setEncodingsMessage,
                       [2, 0, 0, 6, 0, 0, 0, 7, 255, 255, 254, 252,
                        0, 0, 0, 16, 0, 0, 0, 5, 0, 0, 0, 1, 0, 0, 0, 0])
        XCTAssertEqual(VNCPixelFormat.negotiated.bytesPerPixel, 4)
        XCTAssertEqual(VNCPixelFormat.negotiated.bytesPerCPixel, 3)
        XCTAssertTrue(VNCPixelFormat.negotiated.isTightRGB888)
        let bigEndian888 = VNCPixelFormat(bitsPerPixel: 32, depth: 24, bigEndian: true, trueColor: true,
                                          redMax: 255, greenMax: 255, blueMax: 255,
                                          redShift: 16, greenShift: 8, blueShift: 0)
        XCTAssertEqual(bigEndian888.bytesPerCPixel, 3)
        let rgb565 = VNCPixelFormat(bitsPerPixel: 16, depth: 16, bigEndian: false, trueColor: true,
                                    redMax: 31, greenMax: 63, blueMax: 31,
                                    redShift: 11, greenShift: 5, blueShift: 0)
        XCTAssertEqual(rgb565.bytesPerCPixel, 2)
        XCTAssertFalse(rgb565.isTightRGB888)
    }

    func testScrollAccumulatorMapsNaturalScrollingDirection() {
        var accumulator = MXVNCScrollAccumulator()
        // 非精确滚轮：AppKit 已应用自然滚动偏好；正 Y 是向上滚动（按钮 4），正 X 是向左滚动（按钮 6）。
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: 0, scrollingDeltaY: 1, hasPreciseDeltas: false).dy, 1)
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: 0, scrollingDeltaY: -1, hasPreciseDeltas: false).dy, -1)
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: 1, scrollingDeltaY: 0, hasPreciseDeltas: false).dx, -1)
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: -1, scrollingDeltaY: 0, hasPreciseDeltas: false).dx, 1)

        // 触控板精确增量：不足阈值时累积，达到 24 点才产生一步。
        accumulator.reset()
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: 0, scrollingDeltaY: 10, hasPreciseDeltas: true).dy, 0)
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: 0, scrollingDeltaY: 10, hasPreciseDeltas: true).dy, 0)
        let upward = accumulator.consume(scrollingDeltaX: 0, scrollingDeltaY: 4, hasPreciseDeltas: true)
        XCTAssertEqual(upward.dy, 1)
        XCTAssertEqual(upward.dx, 0)
        // 向下 -30 点产生一步并保留 -6 点余量，再 -18 点产生下一步。
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: 0, scrollingDeltaY: -30, hasPreciseDeltas: true).dy, -1)
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: 0, scrollingDeltaY: -18, hasPreciseDeltas: true).dy, -1)
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: 24, scrollingDeltaY: 0, hasPreciseDeltas: true).dx, -1)
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: -48, scrollingDeltaY: 0, hasPreciseDeltas: true).dx, 2)

        // 单次事件最多 8 步，多余步数丢弃；双轴同时滚动各自限幅。
        accumulator.reset()
        let huge = accumulator.consume(scrollingDeltaX: 24 * 100, scrollingDeltaY: -24 * 100, hasPreciseDeltas: true)
        XCTAssertEqual(huge.dx, -8)
        XCTAssertEqual(huge.dy, -8)
        accumulator.reset()
        let mixed = accumulator.consume(scrollingDeltaX: 48, scrollingDeltaY: -72, hasPreciseDeltas: true)
        XCTAssertEqual(mixed.dx, -2)
        XCTAssertEqual(mixed.dy, -3)
        // reset 清除尚未达到阈值的余量。
        accumulator.reset()
        _ = accumulator.consume(scrollingDeltaX: 0, scrollingDeltaY: 20, hasPreciseDeltas: true)
        accumulator.reset()
        XCTAssertEqual(accumulator.consume(scrollingDeltaX: 0, scrollingDeltaY: 10, hasPreciseDeltas: true).dy, 0)
    }

    func testDesktopErrorLocalizedMessagesAreChinese() {
        XCTAssertEqual(DesktopError.invalidFrame.localizedDescription, "VNC 帧数据无效、被截断或压缩流损坏")
        XCTAssertTrue(DesktopError.unsupportedEncoding.localizedDescription.contains("不支持"))
        XCTAssertTrue(DesktopError.invalidFrame.localizedDescription.contains("VNC"))
    }

    // MARK: - CopyRect (1)

    func testCopyRectCopiesSnapshotAndHandlesOverlap() throws {
        let width = 5
        let height = 4
        let decoder = VNCEncodingDecoder(width: width, height: height)
        var fb = Data(count: width * height * 4)
        var expected = VNCTestCanvas(width: width, height: height)
        var raw: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let color: VNCTestRGB = (UInt8(x * 10 + 1), UInt8(y * 20 + 2), UInt8(x + y + 3))
                expected.set(x: x, y: y, color)
                raw += [color.0, color.1, color.2, 0x99]
            }
        }
        try vncDecode(decoder, raw, encoding: 0, w: width, h: height, fb: &fb)
        XCTAssertEqual(Array(fb), expected.pixels)

        // 目标 (1,1,3,2) 与源 (0,0,3,2) 重叠：必须先快照整块源，再写入。
        expected.copyRect(x: 1, y: 1, w: 3, h: 2, fromX: 0, fromY: 0)
        try vncDecode(decoder, [0, 0, 0, 0], encoding: 1, x: 1, y: 1, w: 3, h: 2, fb: &fb)
        XCTAssertEqual(Array(fb), expected.pixels)

        // 第二次复制读取的是上一矩形更新后的帧缓冲。
        expected.copyRect(x: 0, y: 0, w: 2, h: 2, fromX: 3, fromY: 2)
        try vncDecode(decoder, [0, 3, 0, 2], encoding: 1, x: 0, y: 0, w: 2, h: 2, fb: &fb)
        XCTAssertEqual(Array(fb), expected.pixels)

        // 源矩形越界：报错且不改动帧缓冲。
        let before = Array(fb)
        vncAssertDesktopError(try vncDecode(decoder, [0, 4, 0, 0], encoding: 1, w: 2, h: 2, fb: &fb), .invalidFrame)
        XCTAssertEqual(Array(fb), before)
    }

    // MARK: - Hextile (5)

    func testHextileRawRLEAndColouredSubrects() throws {
        let width = 20
        let height = 18
        let decoder = VNCEncodingDecoder(width: width, height: height)
        var fb = Data(count: width * height * 4)
        let background: VNCTestRGB = (10, 20, 30)
        let foreground: VNCTestRGB = (200, 100, 50)
        var expected = VNCTestCanvas(width: width, height: height)
        // Tile A：16×16，指定背景/前景 + 两个非彩色子矩形。
        expected.fill(x: 0, y: 0, w: 16, h: 16, background)
        expected.fill(x: 1, y: 2, w: 3, h: 4, foreground)
        expected.fill(x: 10, y: 11, w: 6, h: 5, foreground)
        // Tile B：3×16，仅 AnySubrects，沿用前一 tile 的背景/前景。
        expected.fill(x: 16, y: 0, w: 3, h: 16, background)
        expected.fill(x: 16, y: 14, w: 3, h: 2, foreground)
        // Tile C：16×1，彩色子矩形，沿用背景，前景失效。
        expected.fill(x: 0, y: 16, w: 16, h: 1, background)
        expected.fill(x: 0, y: 16, w: 5, h: 1, (1, 2, 3))
        expected.fill(x: 7, y: 16, w: 9, h: 1, (250, 240, 230))
        // Tile D：3×1，Raw tile；每像素 4 字节中的填充字节应被忽略。
        expected.fill(x: 16, y: 16, w: 3, h: 1, (9, 8, 7))
        expected.set(x: 17, y: 16, (6, 5, 4))
        expected.set(x: 18, y: 16, (3, 2, 1))

        try vncDecode(decoder, vncVec("hextile_full"), encoding: 5, w: 19, h: 17, fb: &fb)
        XCTAssertEqual(Array(fb), expected.pixels)
        XCTAssertEqual(expected.pixel(x: 19, y: 0), [0, 0, 0, 0])
        XCTAssertEqual(expected.pixel(x: 0, y: 17), [0, 0, 0, 0])
    }

    func testHextileRejectsMalformedTiles() throws {
        let decoder = VNCEncodingDecoder(width: 17, height: 17)
        var fb = Data(count: 17 * 17 * 4)
        // Raw tile 之后不得沿用背景色。
        vncAssertDesktopError(try vncDecode(decoder, vncVec("hextile_raw_then_carry"), encoding: 5,
                                             w: 17, h: 1, fb: &fb), .invalidFrame)
        // 子矩形超出 tile 边界。
        vncAssertDesktopError(try vncDecode(decoder, vncVec("hextile_bad_subrect"), encoding: 5,
                                             w: 4, h: 4, fb: &fb), .invalidFrame)
        // ForegroundSpecified 与 SubrectsColoured 互斥。
        vncAssertDesktopError(try vncDecode(decoder, vncVec("hextile_fg_and_coloured"), encoding: 5,
                                             w: 1, h: 1, fb: &fb), .invalidFrame)
        // 截断的 Raw tile。
        vncAssertDesktopError(try vncDecode(decoder, [0x01, 1, 2], encoding: 5, w: 1, h: 1, fb: &fb), .invalidFrame)
    }

    // MARK: - ZRLE (16)

    func testZRLESolidRawAndPlainRLE() throws {
        // Solid 5×3。
        do {
            let width = 5, height = 3
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncZRLEWire(vncVec("zrle_solid")), encoding: 16, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            expected.fill(x: 0, y: 0, w: width, h: height, (12, 34, 56))
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // Raw 4×2，CPIXEL 为 3 字节 [R,G,B]。
        do {
            let width = 4, height = 2
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncZRLEWire(vncVec("zrle_raw")), encoding: 16, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            for y in 0..<height {
                for x in 0..<width {
                    expected.set(x: x, y: y, (UInt8(x * 20 + 1), UInt8(y * 50 + 2), UInt8(3 + x + y)))
                }
            }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // Plain RLE 30×20=600：长度 7、300（255+44 两字节）、293（255+37）；run 跨行。
        do {
            let width = 30, height = 20
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncZRLEWire(vncVec("zrle_plain_rle")), encoding: 16, w: width, h: height, fb: &fb)
            let flat: [VNCTestRGB] = Array(repeating: (1, 2, 3), count: 7)
                + Array(repeating: (40, 50, 60), count: 300)
                + Array(repeating: (200, 210, 220), count: 293)
            var expected = VNCTestCanvas(width: width, height: height)
            for index in 0..<flat.count { expected.set(x: index % width, y: index / width, flat[index]) }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
    }

    func testZRLEPackedPalettesAndPaletteRLE() throws {
        // 2 色调色板，1bpp，宽 11 非 8 的倍数，每行有填充位。
        do {
            let width = 11, height = 3
            let palette: [VNCTestRGB] = [(10, 20, 30), (200, 210, 220)]
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncZRLEWire(vncVec("zrle_packed2")), encoding: 16, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            for y in 0..<height { for x in 0..<width { expected.set(x: x, y: y, palette[(x + y) % 2]) } }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // 4 色调色板，2bpp，宽 9。
        do {
            let width = 9, height = 3
            let palette: [VNCTestRGB] = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0)]
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncZRLEWire(vncVec("zrle_packed4")), encoding: 16, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            for y in 0..<height { for x in 0..<width { expected.set(x: x, y: y, palette[(x + 2 * y) % 4]) } }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // 16 色调色板，4bpp，宽 7 为奇数。
        do {
            let width = 7, height = 3
            var palette: [VNCTestRGB] = []
            for i in 0..<16 {
                let red = UInt8(i * 16)
                let green = UInt8((15 - i) * 16)
                let blue = UInt8((i * 37) % 256)
                palette.append((red, green, blue))
            }
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncZRLEWire(vncVec("zrle_packed16")), encoding: 16, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            for y in 0..<height { for x in 0..<width { expected.set(x: x, y: y, palette[(x + 3 * y) % 16]) } }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // Palette RLE 30×20=600：单像素 run、255、300（多字节长度）、44。
        do {
            let width = 30, height = 20
            let palette: [VNCTestRGB] = [(10, 0, 0), (0, 20, 0), (0, 0, 30)]
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncZRLEWire(vncVec("zrle_palette_rle")), encoding: 16, w: width, h: height, fb: &fb)
            let flat: [VNCTestRGB] = Array(repeating: palette[0], count: 1)
                + Array(repeating: palette[1], count: 255)
                + Array(repeating: palette[2], count: 300)
                + Array(repeating: palette[0], count: 44)
            var expected = VNCTestCanvas(width: width, height: height)
            for index in 0..<flat.count { expected.set(x: index % width, y: index / width, flat[index]) }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
    }

    func testZRLETileBoundariesAt64Pixels() throws {
        let width = 70, height = 66
        let decoder = VNCEncodingDecoder(width: width, height: height)
        var fb = Data(count: width * height * 4)
        try vncDecode(decoder, vncZRLEWire(vncVec("zrle_boundaries")), encoding: 16, w: width, h: height, fb: &fb)
        var expected = VNCTestCanvas(width: width, height: height)
        expected.fill(x: 0, y: 0, w: 64, h: 64, (11, 22, 33))
        expected.fill(x: 64, y: 0, w: 6, h: 64, (44, 55, 66))
        expected.fill(x: 0, y: 64, w: 64, h: 2, (77, 88, 99))
        expected.fill(x: 64, y: 64, w: 6, h: 2, (111, 122, 133))
        XCTAssertEqual(Array(fb), expected.pixels)
    }

    func testZRLEPersistentAndIndependentStreams() throws {
        let pairs = [("zrle_persistent_chunk1", "zrle_persistent_chunk2"),
                     ("zrle_independent_chunk1", "zrle_independent_chunk2")]
        for (firstName, secondName) in pairs {
            let width = 8, height = 4
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            var expected = VNCTestCanvas(width: width, height: height)
            try vncDecode(decoder, vncZRLEWire(vncVec(firstName)), encoding: 16, w: width, h: height, fb: &fb)
            expected.fill(x: 0, y: 0, w: width, h: height, (90, 91, 92))
            XCTAssertEqual(Array(fb), expected.pixels, firstName)
            // 持久流：第二块是同一 zlib 流的 Z_SYNC_FLUSH 延续（无新头）；独立流：第二块自带 zlib 头。
            try vncDecode(decoder, vncZRLEWire(vncVec(secondName)), encoding: 16,
                          x: 2, y: 1, w: 4, h: 2, fb: &fb)
            expected.fill(x: 2, y: 1, w: 4, h: 2, (93, 94, 95))
            XCTAssertEqual(Array(fb), expected.pixels, secondName)
        }
    }

    func testZRLEIndependentWrappedStreamsReplaceUnfinishedStream() throws {
        let width = 8, height = 4
        let decoder = VNCEncodingDecoder(width: width, height: height)
        var fb = Data(count: width * height * 4)
        var expected = VNCTestCanvas(width: width, height: height)
        let tiles: [[UInt8]] = [[0x01, 90, 91, 92], [0x01, 93, 94, 95], [0x01, 96, 97, 98]]
        let streams = tiles.map { vncDeflateForTest($0, windowBits: MAX_WBITS) }
        for stream in streams { XCTAssertTrue(vncLooksLikeZlibHeader(stream)) }
        try vncDecode(decoder, vncZRLEWire(streams[0]), encoding: 16, w: width, h: height, fb: &fb)
        expected.fill(x: 0, y: 0, w: width, h: height, (90, 91, 92))
        XCTAssertEqual(Array(fb), expected.pixels)
        // 前一条带头流未收到流结束标记，新矩形仍以全新带头流独立压缩。
        try vncDecode(decoder, vncZRLEWire(streams[1]), encoding: 16, x: 2, y: 1, w: 4, h: 2, fb: &fb)
        expected.fill(x: 2, y: 1, w: 4, h: 2, (93, 94, 95))
        XCTAssertEqual(Array(fb), expected.pixels)
        try vncDecode(decoder, vncZRLEWire(streams[2]), encoding: 16, x: 0, y: 2, w: 2, h: 2, fb: &fb)
        expected.fill(x: 0, y: 2, w: 2, h: 2, (96, 97, 98))
        XCTAssertEqual(Array(fb), expected.pixels)
    }

    func testZRLEMalformedAndReservedSubencodingsThrow() {
        let decoder = VNCEncodingDecoder(width: 4, height: 4)
        var fb = Data(count: 4 * 4 * 4)
        // Raw tile 声称 4×2 像素但解压数据不足。
        vncAssertDesktopError(try vncDecode(decoder, vncZRLEWire(vncVec("zrle_truncated_tile")), encoding: 16,
                                             w: 4, h: 2, fb: &fb), .invalidFrame)
        // Plain RLE 长度超过 tile 面积。
        vncAssertDesktopError(try vncDecode(decoder, vncZRLEWire(vncVec("zrle_rle_overrun")), encoding: 16,
                                             w: 4, h: 4, fb: &fb), .invalidFrame)
        // 17 为 ZRLE 保留子编码。
        vncAssertDesktopError(try vncDecode(decoder, vncZRLEWire(vncVec("zrle_reserved_subencoding")), encoding: 16,
                                             w: 1, h: 1, fb: &fb), .unsupportedEncoding)
        // 声明的压缩长度超过实际可读数据。
        vncAssertDesktopError(try vncDecode(decoder, [0, 0, 0, 20, 0x78, 0x9c], encoding: 16,
                                             w: 1, h: 1, fb: &fb), .invalidFrame)
        // 损坏的 zlib 数据。
        vncAssertDesktopError(try vncDecode(decoder, vncZRLEWire([0x78, 0x9c, 0xff, 0xff, 0x00, 0x01]),
                                             encoding: 16, w: 1, h: 1, fb: &fb), .invalidFrame)
    }

    // MARK: - Tight (7)

    func testTightFillAndBasicCopyFilter() throws {
        // FillCompression 仅写入目标矩形。
        do {
            let width = 6, height = 4
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncVec("tight_fill"), encoding: 7, x: 1, y: 1, w: 3, h: 2, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            expected.fill(x: 1, y: 1, w: 3, h: 2, (9, 8, 7))
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // BasicCompression + CopyFilter，16×12，zlib 压缩的 3 字节 TPIXEL。
        do {
            let width = 16, height = 12
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncVec("tight_copy_compressed"), encoding: 7, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            for y in 0..<height {
                for x in 0..<width {
                    expected.set(x: x, y: y, (UInt8((x * 16) & 255), UInt8((y * 20) & 255), UInt8(((x + y) * 8) & 255)))
                }
            }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // 过滤后数据 9 字节 < 12：不经 zlib、无长度前缀。
        do {
            let width = 3, height = 1
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncVec("tight_copy_small"), encoding: 7, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            expected.set(x: 0, y: 0, (1, 2, 3))
            expected.set(x: 1, y: 0, (4, 5, 6))
            expected.set(x: 2, y: 0, (7, 8, 9))
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // BasicCompression Without Zlib（0x0A）：2×2 原始 TPIXEL。
        do {
            let width = 2, height = 2
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncVec("tight_nozlib_copy"), encoding: 7, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            expected.set(x: 0, y: 0, (1, 2, 3))
            expected.set(x: 1, y: 0, (4, 5, 6))
            expected.set(x: 0, y: 1, (7, 8, 9))
            expected.set(x: 1, y: 1, (10, 11, 12))
            XCTAssertEqual(Array(fb), expected.pixels)
        }
    }

    func testTightPaletteFilters() throws {
        let red: VNCTestRGB = (255, 0, 0)
        let blue: VNCTestRGB = (0, 0, 255)
        // 2 色调色板：调色板在线上未压缩，索引 1bpp 经 stream 1 的 zlib 压缩。
        do {
            let width = 13, height = 10
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncVec("tight_palette_mono"), encoding: 7, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            for y in 0..<height {
                for x in 0..<width { expected.set(x: x, y: y, (x + y) % 2 == 0 ? red : blue) }
            }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // 3 色调色板：每像素 1 字节索引，使用 stream 2。
        do {
            let width = 10, height = 5
            let palette: [VNCTestRGB] = [(5, 10, 15), (100, 110, 120), (200, 210, 220)]
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncVec("tight_palette_indexed"), encoding: 7, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            for y in 0..<height {
                for x in 0..<width { expected.set(x: x, y: y, palette[(x + 2 * y) % 3]) }
            }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // 索引数据仅 1 字节：直接发送，不压缩。
        do {
            let width = 6, height = 1
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncVec("tight_palette_small"), encoding: 7, w: width, h: height, fb: &fb)
            let bits = [1, 0, 1, 1, 0, 0]
            var expected = VNCTestCanvas(width: width, height: height)
            for x in 0..<width { expected.set(x: x, y: 0, bits[x] == 1 ? blue : red) }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
    }

    func testTightGradientFilter() throws {
        // 8×6 渐变 + 跳变，经 GradientFilter 后 zlib 压缩（stream 3）。
        do {
            let width = 8, height = 6
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, vncVec("tight_gradient"), encoding: 7, w: width, h: height, fb: &fb)
            var expected = VNCTestCanvas(width: width, height: height)
            for y in 0..<height {
                for x in 0..<width {
                    expected.set(x: x, y: y, (UInt8((x * 37 + y * 11 + 50) % 256),
                                                UInt8((x * x * 7 + y * 23 + 20) % 256),
                                                UInt8(((x + y) * 29 + 90) % 256)))
                }
            }
            XCTAssertEqual(Array(fb), expected.pixels)
        }
        // 2×1 渐变过滤数据 6 字节 < 12：直接发送。
        do {
            let decoder = VNCEncodingDecoder(width: 2, height: 1)
            var fb = Data(count: 2 * 4)
            try vncDecode(decoder, vncVec("tight_gradient_small"), encoding: 7, w: 2, h: 1, fb: &fb)
            var expected = VNCTestCanvas(width: 2, height: 1)
            expected.set(x: 0, y: 0, (10, 20, 30))
            expected.set(x: 1, y: 0, (60, 80, 100))
            XCTAssertEqual(Array(fb), expected.pixels)
        }
    }

    func testTightPersistentStreamsAndResetControlBit() throws {
        let width = 16, height = 12
        let decoder = VNCEncodingDecoder(width: width, height: height)
        var fb = Data(count: width * height * 4)

        func pattern1(_ x: Int, _ y: Int) -> VNCTestRGB {
            (UInt8((x * 16) & 255), UInt8((y * 20) & 255), UInt8(((x + y) * 8) & 255))
        }
        func pattern2(_ x: Int, _ y: Int) -> VNCTestRGB {
            (UInt8((255 - x * 16) & 255), UInt8((255 - y * 20) & 255), UInt8((x * 7 + y * 3) & 255))
        }
        func pattern3(_ x: Int, _ y: Int) -> VNCTestRGB {
            (UInt8((x * 30 + 3) & 255), UInt8((y * 19 + 7) & 255), UInt8(((x + y) * 11) & 255))
        }

        // 矩形 1：stream 0 的持久 zlib 流首次使用（带 zlib 头），Z_SYNC_FLUSH 不结束流。
        let chunk1 = vncVec("tight_copy_stream_chunk1")
        try vncDecode(decoder, [0x00] + vncCompactLength(chunk1.count) + chunk1, encoding: 7,
                      w: width, h: height, fb: &fb)
        var expected = VNCTestCanvas(width: width, height: height)
        for y in 0..<height { for x in 0..<width { expected.set(x: x, y: y, pattern1(x, y)) } }
        XCTAssertEqual(Array(fb), expected.pixels)

        // 矩形 2：同一 stream 0 的延续块（无 zlib 头、无 reset 位）。
        let chunk2 = vncVec("tight_persistent_chunk2")
        try vncDecode(decoder, [0x00] + vncCompactLength(chunk2.count) + chunk2, encoding: 7,
                      w: width, h: height, fb: &fb)
        expected = VNCTestCanvas(width: width, height: height)
        for y in 0..<height { for x in 0..<width { expected.set(x: x, y: y, pattern2(x, y)) } }
        XCTAssertEqual(Array(fb), expected.pixels)

        // 矩形 3：控制字节 0x01 要求重置 stream 0；随后是带新 zlib 头的独立块，仅更新左半 8×12。
        try vncDecode(decoder, vncVec("tight_reset_rect"), encoding: 7, w: 8, h: height, fb: &fb)
        expected.fill(x: 0, y: 0, w: 8, h: height, (0, 0, 0))
        for y in 0..<height { for x in 0..<8 { expected.set(x: x, y: y, pattern3(x, y)) } }
        for y in 0..<height { for x in 8..<width { expected.set(x: x, y: y, pattern2(x, y)) } }
        XCTAssertEqual(Array(fb), expected.pixels)
    }

    func testTightRawPersistentStreamContinuesWhenChunkStartsWithZlibHeader() throws {
        var payload = [UInt8](repeating: 0x50, count: 32)
        payload += [0x78, 0x9c]
        payload += [UInt8](repeating: 0x51, count: 40)
        let compressed = vncDeflateForTest(payload, level: 0, windowBits: -MAX_WBITS)
        guard let split = compressed.indices.dropLast().first(where: {
            compressed[$0] == 0x78 && compressed[$0 + 1] == 0x9c
        }) else {
            XCTFail("stored block payload marker missing")
            return
        }
        let firstChunk = Array(compressed[..<split])
        let continuation = Array(compressed[split...])
        XCTAssertFalse(vncLooksLikeZlibHeader(firstChunk))
        XCTAssertTrue(vncLooksLikeZlibHeader(continuation))
        let state = VNCTightStreamState()
        let first = try state.inflate(streamID: 0, input: firstChunk, maxOutput: payload.count)
        XCTAssertEqual(first, Array(payload[..<32]))
        let second = try state.inflate(streamID: 0, input: continuation, maxOutput: payload.count)
        XCTAssertEqual(first + second, payload)
    }

    func testZlibInflateRejectsOversizedOutputAndInvalidatesFailedStream() throws {
        let payload = [UInt8](repeating: 0x5a, count: 70_000)
        let compressed = vncDeflateForTest(payload, windowBits: MAX_WBITS)
        let stream = VNCZlibInflateStream()
        try stream.reset(rawDeflate: false)
        // 70000 字节跨过 64 KiB 输出缓冲：超限发生在已解出部分数据之后。
        vncAssertDesktopError(try _ = stream.inflate(compressed, maxOutput: payload.count - 1), .invalidFrame)
        vncAssertDesktopError(try _ = stream.inflate(compressed, maxOutput: payload.count * 2), .invalidState)
        try stream.reset(rawDeflate: false)
        XCTAssertEqual(try stream.inflate(compressed, maxOutput: payload.count), payload)
    }

    func testTightJPEGCompressionAndRectangleAdaptation() throws {
        // 原生尺寸 24×16。
        do {
            let width = 24, height = 16
            let jpeg = vncMakeTestJPEG(width: width, height: height)
            let wire = [UInt8(0x90)] + vncCompactLength(jpeg.count) + jpeg
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, wire, encoding: 7, w: width, h: height, fb: &fb)
            let pixels = Array(fb)
            XCTAssertEqual(pixels.count, width * height * 4)
            for index in stride(from: 3, to: pixels.count, by: 4) { XCTAssertEqual(pixels[index], 255) }
            func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(pixels[((y * width + x) * 4)..<((y * width + x) * 4 + 4)]) }
            // 每个采样点位于一个 8×8 MCU 内部，远离颜色分界，避免 JPEG 色度子采样干扰。
            let topLeft = pixel(3, 3)
            XCTAssertGreaterThan(topLeft[0], 180); XCTAssertLessThan(topLeft[1], 80); XCTAssertLessThan(topLeft[2], 80)
            let topRight = pixel(20, 3)
            XCTAssertGreaterThan(topRight[1], 180); XCTAssertLessThan(topRight[0], 80); XCTAssertLessThan(topRight[2], 80)
            let bottomLeft = pixel(3, 12)
            XCTAssertGreaterThan(bottomLeft[2], 180); XCTAssertLessThan(bottomLeft[0], 80); XCTAssertLessThan(bottomLeft[1], 80)
            let bottomRight = pixel(20, 12)
            XCTAssertGreaterThan(bottomRight[0], 180); XCTAssertGreaterThan(bottomRight[1], 180); XCTAssertLessThan(bottomRight[2], 80)
        }
        // JPEG 源尺寸 12×8，目标矩形 24×16：缩放到矩形并输出 RGBA。
        do {
            let width = 24, height = 16
            let jpeg = vncMakeTestJPEG(width: 12, height: 8)
            let wire = [UInt8(0x90)] + vncCompactLength(jpeg.count) + jpeg
            let decoder = VNCEncodingDecoder(width: width, height: height)
            var fb = Data(count: width * height * 4)
            try vncDecode(decoder, wire, encoding: 7, w: width, h: height, fb: &fb)
            let pixels = Array(fb)
            for index in stride(from: 3, to: pixels.count, by: 4) { XCTAssertEqual(pixels[index], 255) }
            func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(pixels[((y * width + x) * 4)..<((y * width + x) * 4 + 4)]) }
            let topLeft = pixel(2, 2)
            XCTAssertGreaterThan(topLeft[0], 150); XCTAssertLessThan(topLeft[1], 110); XCTAssertLessThan(topLeft[2], 110)
            let topRight = pixel(21, 2)
            XCTAssertGreaterThan(topRight[1], 150); XCTAssertLessThan(topRight[0], 110); XCTAssertLessThan(topRight[2], 110)
            let bottomLeft = pixel(2, 13)
            XCTAssertGreaterThan(bottomLeft[2], 150); XCTAssertLessThan(bottomLeft[0], 110); XCTAssertLessThan(bottomLeft[1], 110)
            let bottomRight = pixel(21, 13)
            XCTAssertGreaterThan(bottomRight[0], 150); XCTAssertGreaterThan(bottomRight[1], 150); XCTAssertLessThan(bottomRight[2], 110)
        }
    }

    func testTightJPEGRejectsOversizedSourceDimensions() throws {
        let sourceWidth = 24, sourceHeight = 16
        let jpeg = vncMakeTestJPEG(width: sourceWidth, height: sourceHeight)
        let wire = [UInt8]([0x90]) + vncCompactLength(jpeg.count) + jpeg
        func assertRejected(_ decoder: VNCEncodingDecoder, file: StaticString = #filePath, line: UInt = #line) {
            var fb = Data([UInt8](repeating: 0xA5, count: decoder.width * decoder.height * 4))
            let untouched = fb
            vncAssertDesktopError(try vncDecode(decoder, wire, encoding: 7, w: decoder.width, h: decoder.height,
                                                 fb: &fb), .invalidFrame, file: file, line: line)
            XCTAssertEqual(fb, untouched, file: file, line: line)
        }
        assertRejected(VNCEncodingDecoder(width: sourceWidth, height: sourceHeight,
                                          maxJPEGSourcePixels: sourceWidth * sourceHeight - 1))
        assertRejected(VNCEncodingDecoder(width: sourceWidth, height: sourceHeight,
                                          maxJPEGSourceEdge: sourceWidth - 1))
        assertRejected(VNCEncodingDecoder(width: 8, height: 4, maxJPEGSourceToTargetRatio: 2))

        let decoder = VNCEncodingDecoder(width: 12, height: 8, maxJPEGSourcePixels: sourceWidth * sourceHeight,
                                         maxJPEGSourceEdge: sourceWidth, maxJPEGSourceToTargetRatio: 2)
        var fb = Data(count: 12 * 8 * 4)
        try vncDecode(decoder, wire, encoding: 7, w: 12, h: 8, fb: &fb)
        let pixels = Array(fb)
        for index in stride(from: 3, to: pixels.count, by: 4) { XCTAssertEqual(pixels[index], 255) }
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(pixels[((y * 12 + x) * 4)..<((y * 12 + x) * 4 + 4)]) }
        let topLeft = pixel(2, 2)
        XCTAssertGreaterThan(topLeft[0], 150); XCTAssertLessThan(topLeft[1], 110); XCTAssertLessThan(topLeft[2], 110)
        let topRight = pixel(9, 2)
        XCTAssertGreaterThan(topRight[1], 150); XCTAssertLessThan(topRight[0], 110); XCTAssertLessThan(topRight[2], 110)
        let bottomLeft = pixel(2, 5)
        XCTAssertGreaterThan(bottomLeft[2], 150); XCTAssertLessThan(bottomLeft[0], 110); XCTAssertLessThan(bottomLeft[1], 110)
        let bottomRight = pixel(9, 5)
        XCTAssertGreaterThan(bottomRight[0], 150); XCTAssertGreaterThan(bottomRight[1], 150); XCTAssertLessThan(bottomRight[2], 110)
    }

    func testTightJPEGBoundsUseEXIFDisplayDimensions() throws {
        let jpeg = vncMakeTestJPEG(width: 24, height: 16, orientation: 6)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(Data(jpeg) as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, 6)
        let wire = [UInt8]([0x90]) + vncCompactLength(jpeg.count) + jpeg
        let decoder = VNCEncodingDecoder(width: 16, height: 24, maxJPEGSourcePixels: 24 * 16,
                                         maxJPEGSourceEdge: 24, maxJPEGSourceToTargetRatio: 1)
        var fb = Data(count: 16 * 24 * 4)
        try vncDecode(decoder, wire, encoding: 7, w: 16, h: 24, fb: &fb)
        for index in stride(from: 3, to: fb.count, by: 4) { XCTAssertEqual(fb[index], 255) }
    }

    func testTightJPEGEXIFOrientation6RotatesActualPixels() throws {
        // 2×2 象限：左上红、右上绿、左下蓝、右下黄；EXIF 6 顺时针 90° 后
        // 左上蓝、右上红、左下黄、右下绿。
        let jpeg = vncMakeTestJPEG(width: 2, height: 2, orientation: 6)
        let wire = [UInt8]([0x90]) + vncCompactLength(jpeg.count) + jpeg
        let decoder = VNCEncodingDecoder(width: 2, height: 2)
        var fb = Data(count: 2 * 2 * 4)
        try vncDecode(decoder, wire, encoding: 7, w: 2, h: 2, fb: &fb)
        func sample(_ x: Int, _ y: Int) -> [UInt8] {
            let i = (y * 2 + x) * 4
            return Array(fb[i..<(i + 3)])
        }
        func near(_ a: [UInt8], _ b: [UInt8]) -> Bool {
            zip(a, b).allSatisfy { abs(Int($0) - Int($1)) <= 28 }
        }
        XCTAssertTrue(near(sample(0, 0), [0, 0, 255]), "EXIF 6 左上应为蓝: \(sample(0, 0))")
        XCTAssertTrue(near(sample(1, 0), [255, 0, 0]), "EXIF 6 右上应为红: \(sample(1, 0))")
        XCTAssertTrue(near(sample(0, 1), [255, 255, 0]), "EXIF 6 左下应为黄: \(sample(0, 1))")
        XCTAssertTrue(near(sample(1, 1), [0, 255, 0]), "EXIF 6 右下应为绿: \(sample(1, 1))")
    }

    func testTightJPEGEXIFTransposeAndTransverseAndCCWRotate() throws {
        // 2×2 象限：TL红、TR绿、BL蓝、BR黄
        let cases: [(Int, [UInt8], [UInt8], [UInt8], [UInt8])] = [
            (5, [255, 0, 0], [0, 0, 255], [0, 255, 0], [255, 255, 0]), // 转置
            (7, [255, 255, 0], [0, 255, 0], [0, 0, 255], [255, 0, 0]), // 副对角线转置
            (8, [0, 255, 0], [255, 255, 0], [255, 0, 0], [0, 0, 255]), // 逆时针 90°
        ]
        func near(_ a: [UInt8], _ b: [UInt8]) -> Bool {
            zip(a, b).allSatisfy { abs(Int($0) - Int($1)) <= 28 }
        }
        for (orientation, tl, tr, bl, br) in cases {
            let jpeg = vncMakeTestJPEG(width: 2, height: 2, orientation: orientation)
            let wire = [UInt8]([0x90]) + vncCompactLength(jpeg.count) + jpeg
            let decoder = VNCEncodingDecoder(width: 2, height: 2)
            var fb = Data(count: 2 * 2 * 4)
            try vncDecode(decoder, wire, encoding: 7, w: 2, h: 2, fb: &fb)
            func sample(_ x: Int, _ y: Int) -> [UInt8] {
                let i = (y * 2 + x) * 4
                return Array(fb[i..<(i + 3)])
            }
            XCTAssertTrue(near(sample(0, 0), tl), "EXIF \(orientation) TL: \(sample(0, 0))")
            XCTAssertTrue(near(sample(1, 0), tr), "EXIF \(orientation) TR: \(sample(1, 0))")
            XCTAssertTrue(near(sample(0, 1), bl), "EXIF \(orientation) BL: \(sample(0, 1))")
            XCTAssertTrue(near(sample(1, 1), br), "EXIF \(orientation) BR: \(sample(1, 1))")
        }
    }

    func testByteReaderPushBackWorksOnStreamReader() throws {
        var chunks: [[UInt8]] = [[0x01, 0x02], [0x03, 0x04, 0x05], [0x06]]
        var cursor = 0
        var reader = VNCByteReader(stream: { count in
            var out: [UInt8] = []
            while out.count < count && cursor < chunks.count {
                let need = count - out.count
                let take = min(need, chunks[cursor].count)
                out.append(contentsOf: chunks[cursor].prefix(take))
                if take == chunks[cursor].count { cursor += 1 }
                else { chunks[cursor].removeFirst(take) }
            }
            return out
        })
        let head = try reader.read(3)
        XCTAssertEqual(head, [1, 2, 3])
        reader.pushBack([9, 8])
        XCTAssertEqual(try reader.readByte(), 9)
        XCTAssertEqual(try reader.read(2), [8, 4])
        XCTAssertEqual(try reader.read(2), [5, 6])
    }

    func testPrefixedEncodingsAdvertiseTightPNG() {
        XCTAssertTrue(VNCEncodingID.preferred.contains(VNCEncodingID.tightPNG))
        let msg = VNCEncodingID.setEncodingsMessage
        XCTAssertEqual(msg[3], UInt8(VNCEncodingID.preferred.count))
        let png = UInt32(bitPattern: VNCEncodingID.tightPNG)
        let expected: [UInt8] = [UInt8((png >> 24) & 0xff), UInt8((png >> 16) & 0xff),
                                 UInt8((png >> 8) & 0xff), UInt8(png & 0xff)]
        XCTAssertTrue(msg.contains(expected))
        XCTAssertEqual(expected, [0xff, 0xff, 0xfe, 0xfc])
    }

    func testTightPNGSubencodingDecodesRealPNG() throws {
        let png = vncMakeTestPNG(width: 2, height: 2)
        let wire = [UInt8(0xA0)] + vncCompactLength(png.count) + png
        var expected = VNCTestCanvas(width: 2, height: 2)
        expected.set(x: 0, y: 0, (255, 0, 0))
        expected.set(x: 1, y: 0, (0, 255, 0))
        expected.set(x: 0, y: 1, (0, 0, 255))
        expected.set(x: 1, y: 1, (255, 255, 0))
        // 顶层编码 7 与 -260 走同一条 Tight 线格式，真 PNG 像素值必须一致。
        for encoding in [VNCEncodingID.tight, VNCEncodingID.tightPNG] {
            let decoder = VNCEncodingDecoder(width: 2, height: 2)
            var fb = Data(count: 2 * 2 * 4)
            try vncDecode(decoder, wire, encoding: encoding, w: 2, h: 2, fb: &fb)
            XCTAssertEqual(Array(fb), expected.pixels, "encoding \(encoding) 像素不匹配")
        }
    }

    func testRawRectangleSupports16bppRGB565PixelFormat() throws {
        let fmt = VNCPixelFormat(bitsPerPixel: 16, depth: 16, bigEndian: false, trueColor: true,
                                 redMax: 31, greenMax: 63, blueMax: 31,
                                 redShift: 11, greenShift: 5, blueShift: 0)
        let decoder = VNCEncodingDecoder(width: 2, height: 1, format: fmt)
        // 纯红 (31<<11)=0xF800, 纯绿 (63<<5)=0x07E0，小端字节序。
        let wire: [UInt8] = [0x00, 0xF8, 0xE0, 0x07]
        var fb = Data(count: 2 * 1 * 4)
        try vncDecode(decoder, wire, encoding: 0, w: 2, h: 1, fb: &fb)
        XCTAssertEqual(Array(fb), [255, 0, 0, 255, 0, 255, 0, 255])
    }

    func testTightRejectsUnsupportedSubencodingsAndMalformedData() {
        let decoder = VNCEncodingDecoder(width: 4, height: 4)
        var fb = Data(count: 4 * 4 * 4)
        vncAssertDesktopError(try vncDecode(decoder, vncVec("tight_unsupported_mode"), encoding: 7,
                                             w: 1, h: 1, fb: &fb), .unsupportedEncoding)
        vncAssertDesktopError(try vncDecode(decoder, vncVec("tight_bad_filter"), encoding: 7,
                                             w: 1, h: 1, fb: &fb), .unsupportedEncoding)
        // JPEG 数据损坏 / 长度为 0。
        vncAssertDesktopError(try vncDecode(decoder, [0x90, 3, 1, 2, 3], encoding: 7,
                                             w: 1, h: 1, fb: &fb), .invalidFrame)
        vncAssertDesktopError(try vncDecode(decoder, [0x90, 0], encoding: 7,
                                             w: 1, h: 1, fb: &fb), .invalidFrame)
        // 调色板索引越界：3×1，3 色，数据不足 12 字节直接发送 [0,1,5]。
        let badPalette: [UInt8] = [0x60, 0x01, 0x02, 5, 10, 15, 100, 110, 120, 200, 210, 220, 0, 1, 5]
        vncAssertDesktopError(try vncDecode(decoder, badPalette, encoding: 7, w: 3, h: 1, fb: &fb), .invalidFrame)
        // 压缩数据被截断。
        vncAssertDesktopError(try vncDecode(decoder, [0x00, 2, 0x78, 0x9c], encoding: 7,
                                             w: 4, h: 4, fb: &fb), .invalidFrame)
    }

    func testCompactLengthBoundaries() throws {
        let cases: [(Int, [UInt8])] = [
            (0, [0x00]), (127, [0x7f]), (128, [0x80, 0x01]), (10000, [0x90, 0x4e]),
            (16383, [0xff, 0x7f]), (16384, [0x80, 0x80, 0x01]), (4194303, [0xff, 0xff, 0xff])
        ]
        let decoder = VNCEncodingDecoder(width: 1, height: 1)
        for (value, encoded) in cases {
            XCTAssertEqual(vncCompactLength(value), encoded)
            var reader = VNCByteReader(bytes: encoded + [0xAA, 0xBB])
            XCTAssertEqual(try decoder.readCompactLength(reader: &reader), value)
            XCTAssertEqual(try reader.readByte(), 0xAA)
        }
    }

    // MARK: - 真实 RFB 回环：SetEncodings 后由服务器逐帧选择各编码

    func testLoopbackNegotiatesEncodingsAndDecodesAllViaNextFrame() throws {
        let width = 16, height = 12
        var updates: [[UInt8]] = []
        var expectedFrames: [[UInt8]] = []

        // Frame 0：Raw 全屏建立初始帧。
        var canvas = VNCTestCanvas(width: width, height: height)
        var rawPayload: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let color: VNCTestRGB = (UInt8((x * 10 + 1) & 255), UInt8((y * 15 + 2) & 255), 30)
                canvas.set(x: x, y: y, color)
                rawPayload += [color.0, color.1, color.2, 0x00]
            }
        }
        updates.append(vncFramebufferUpdate([vncRect(x: 0, y: 0, w: width, h: height, encoding: 0, payload: rawPayload)]))
        expectedFrames.append(canvas.pixels)

        // Frame 1：Tight Fill 全屏。
        updates.append(vncFramebufferUpdate([vncRect(x: 0, y: 0, w: width, h: height, encoding: 7,
                                                     payload: [0x80, 7, 77, 177])]))
        canvas.fill(x: 0, y: 0, w: width, h: height, (7, 77, 177))
        expectedFrames.append(canvas.pixels)

        // Frame 2：Tight Basic CopyFilter 全屏。
        updates.append(vncFramebufferUpdate([vncRect(x: 0, y: 0, w: width, h: height, encoding: 7,
                                                     payload: vncVec("tight_copy_compressed"))]))
        canvas = VNCTestCanvas(width: width, height: height)
        for y in 0..<height {
            for x in 0..<width {
                canvas.set(x: x, y: y, (UInt8((x * 16) & 255), UInt8((y * 20) & 255), UInt8(((x + y) * 8) & 255)))
            }
        }
        expectedFrames.append(canvas.pixels)

        // Frame 3：ZRLE solid 全屏（16×12 单 tile）。
        updates.append(vncFramebufferUpdate([vncRect(x: 0, y: 0, w: width, h: height, encoding: 16,
                                                     payload: vncZRLEWire(vncVec("zrle_solid")))]))
        canvas.fill(x: 0, y: 0, w: width, h: height, (12, 34, 56))
        expectedFrames.append(canvas.pixels)

        // Frame 4：Hextile 单 tile（16×12）背景 + 两个前景子矩形。
        let hextilePayload: [UInt8] = [0x0E, 20, 40, 60, 0, 220, 200, 180, 0, 2,
                                       0x00, 0x32, 0xA8, 0x53]
        updates.append(vncFramebufferUpdate([vncRect(x: 0, y: 0, w: width, h: height, encoding: 5,
                                                     payload: hextilePayload)]))
        canvas.fill(x: 0, y: 0, w: width, h: height, (20, 40, 60))
        canvas.fill(x: 0, y: 0, w: 4, h: 3, (220, 200, 180))
        canvas.fill(x: 10, y: 8, w: 6, h: 4, (220, 200, 180))
        expectedFrames.append(canvas.pixels)

        // Frame 5：CopyRect 将左上 8×6 复制到重叠区域 (4,3)。
        updates.append(vncFramebufferUpdate([vncRect(x: 4, y: 3, w: 8, h: 6, encoding: 1,
                                                     payload: [0, 0, 0, 0])]))
        canvas.copyRect(x: 4, y: 3, w: 8, h: 6, fromX: 0, fromY: 0)
        expectedFrames.append(canvas.pixels)

        // Frame 6：Raw 局部增量补丁，保持已有帧其余部分。
        var patch: [UInt8] = []
        let patchColors: [VNCTestRGB] = [(1, 2, 3), (4, 5, 6), (7, 8, 9), (250, 251, 252), (11, 12, 13), (14, 15, 16)]
        for (index, color) in patchColors.enumerated() {
            let x = 2 + index % 3
            let y = 1 + index / 3
            canvas.set(x: x, y: y, color)
            patch += [color.0, color.1, color.2, 0x77]
        }
        updates.append(vncFramebufferUpdate([vncRect(x: 2, y: 1, w: 3, h: 2, encoding: 0, payload: patch)]))
        expectedFrames.append(canvas.pixels)

        // Frame 7：同一 FramebufferUpdate 内两个矩形——Hextile 纯色块，随后 CopyRect 引用本帧当前内容。
        let hextileSolid: [UInt8] = [0x02, 111, 22, 33, 0]
        updates.append(vncFramebufferUpdate([
            vncRect(x: 0, y: 0, w: 4, h: 4, encoding: 5, payload: hextileSolid),
            vncRect(x: 12, y: 0, w: 4, h: 4, encoding: 1, payload: [0, 0, 0, 8])
        ]))
        canvas.fill(x: 0, y: 0, w: 4, h: 4, (111, 22, 33))
        canvas.copyRect(x: 12, y: 0, w: 4, h: 4, fromX: 0, fromY: 8)
        expectedFrames.append(canvas.pixels)

        let server = try VNCLoopbackServer(width: width, height: height, updates: updates)
        let client = try server.makeClient()
        defer { client.close(); server.wait() }
        let name = try client.connect()
        XCTAssertEqual(name, "VNC")
        for (index, expected) in expectedFrames.enumerated() {
            let frame = try client.nextFrame()
            XCTAssertEqual(frame.width, width)
            XCTAssertEqual(frame.height, height)
            XCTAssertEqual(Array(frame.rgba), expected, "frame \(index) 像素不匹配")
        }
        client.close()
        server.wait()
        XCTAssertNil(server.failure)
        XCTAssertEqual(server.pixelFormat, [0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 0, 8, 16, 0, 0, 0])
        XCTAssertEqual(server.setEncodings, VNCEncodingID.setEncodingsMessage)
        XCTAssertEqual(server.requests.count, updates.count)
        for (index, request) in server.requests.enumerated() {
            XCTAssertEqual(request.count, 10)
            XCTAssertEqual(Array(request.prefix(2)), [3, index == 0 ? 0 : 1])
            XCTAssertEqual(Array(request.suffix(4)), [0, 16, 0, 12])
        }
    }

    func testLoopbackDispatchesTightPNGEncodingIDRectangle() throws {
        // 服务器直接以顶层编码 -260 发送 2×2 真 PNG 矩形，客户端须经网络分发解码出正确像素。
        let png = vncMakeTestPNG(width: 2, height: 2)
        let update = vncFramebufferUpdate([
            vncRect(x: 0, y: 0, w: 2, h: 2, encoding: VNCEncodingID.tightPNG,
                    payload: [UInt8(0xA0)] + vncCompactLength(png.count) + png),
            vncRect(x: 2, y: 0, w: 2, h: 2, encoding: 7, payload: [0x80, 12, 34, 56])
        ])
        let server = try VNCLoopbackServer(width: 4, height: 2, updates: [update])
        let client = try server.makeClient()
        defer {
            client.close()
            server.wait()
            XCTAssertNil(server.failure)
        }
        _ = try client.connect()
        let frame = try client.nextFrame()
        XCTAssertEqual(Array(frame.rgba),
                       [255, 0, 0, 255, 0, 255, 0, 255, 12, 34, 56, 255, 12, 34, 56, 255,
                        0, 0, 255, 255, 255, 255, 0, 255, 12, 34, 56, 255, 12, 34, 56, 255])
    }

    func testLoopbackSendWheelEmitsButtonPressReleasePairsAtTrackedPointer() throws {
        let server = try VNCLoopbackServer(width: 2, height: 2, updates: [])
        let client = try server.makeClient()
        defer { client.close(); server.wait() }
        _ = try client.connect()

        // 尚未移动指针时使用默认位置 (0,0)。
        try client.sendWheel(dx: 0, dy: 1)
        // 坐标被夹取到帧范围 (1,0)，后续滚轮保持该位置。
        try client.sendPointer(x: 7, y: -3, buttons: 0)
        try client.sendWheel(dx: 0, dy: 1)       // 上：按钮 4，mask 8
        try client.sendWheel(dx: 0, dy: -1)      // 下：按钮 5，mask 16
        try client.sendWheel(dx: -1, dy: 0)      // 左：按钮 6，mask 32
        try client.sendWheel(dx: 1, dy: 0)       // 右：按钮 7，mask 64
        try client.sendWheel(dx: 2, dy: -2)      // 先纵向两步向下，再横向两步向右
        try client.sendWheel(dx: 0, dy: 0)       // 空操作不发送字节
        try client.sendPointer(x: 0, y: 1, buttons: 0)
        try client.sendWheel(dx: 0, dy: 1)       // 在新位置 (0,1) 向上滚轮
        client.close()
        server.wait()
        XCTAssertNil(server.failure)

        func pair(_ mask: UInt8, _ x: UInt8, _ y: UInt8) -> [UInt8] {
            [5, mask, 0, x, 0, y, 5, 0, 0, x, 0, y]
        }
        var expected: [UInt8] = []
        expected += pair(8, 0, 0)
        expected += [5, 0, 0, 1, 0, 0]
        expected += pair(8, 1, 0)
        expected += pair(16, 1, 0)
        expected += pair(32, 1, 0)
        expected += pair(64, 1, 0)
        expected += pair(16, 1, 0) + pair(16, 1, 0)
        expected += pair(64, 1, 0) + pair(64, 1, 0)
        expected += [5, 0, 0, 0, 0, 1]
        expected += pair(8, 0, 1)
        XCTAssertEqual(server.inputBytes, expected)
        XCTAssertEqual(server.setEncodings, VNCEncodingID.setEncodingsMessage)
    }

    // MARK: - 慢速分片、TLS-first、混合格式与重连

    private func vncSlowReader(_ bytes: [UInt8], chunk: Int = 2) -> VNCByteReader {
        var offset = 0
        return VNCByteReader(stream: { count in
            var out: [UInt8] = []
            while out.count < count && offset < bytes.count {
                let take = min(count - out.count, min(chunk, bytes.count - offset))
                out.append(contentsOf: bytes[offset..<(offset + take)])
                offset += take
            }
            return out
        })
    }

    func testTLSFirstHandshakeDecodesSlowFragmentedFrame() throws {
        let png = vncMakeTestPNG(width: 4, height: 4)
        let payload = [UInt8(0xA0)] + vncCompactLength(png.count) + png
        let update = vncFramebufferUpdate([vncRect(x: 0, y: 0, w: 4, h: 4, encoding: 7, payload: payload)])
        let server = try VNCTLSLoopbackServer(updates: [update], chunkSize: 7, chunkDelayMs: 0.3)
        let client = try server.makeClient(anchorDER: server.anchorDER)
        defer { client.close() }
        XCTAssertEqual(try client.connect(), "TLS-VNC")
        let frame = try client.nextFrame()
        XCTAssertEqual(frame.width, 4)
        XCTAssertEqual(frame.height, 4)
        var expected = VNCTestCanvas(width: 4, height: 4)
        let colors: [VNCTestRGB] = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0)]
        for y in 0..<4 {
            for x in 0..<4 { expected.set(x: x, y: y, colors[(y * 4 + x) % colors.count]) }
        }
        XCTAssertEqual(Array(frame.rgba), expected.pixels)
        client.close()
        let rec = server.connection(0)
        XCTAssertEqual(rec?.tls, "ok")
        XCTAssertEqual(rec?.securityType, 2)
        XCTAssertEqual(rec?.authBytes, 16)
        XCTAssertEqual(rec?.pixelFormat, "000000002018000100ff00ff00ff000810000000")
        XCTAssertEqual(rec?.frameRequests, 1)
        XCTAssertEqual(rec?.sentUpdates, 1)
    }

    func testTLSFirstRejectsPlainServerAndUntrustedAnchor() throws {
        let plain = try VNCLoopbackServer(width: 4, height: 4, updates: [])
        let plainRecord = BookmarkTemplate.record(for: .vnc, host: "127.0.0.1", port: plain.port, user: nil)!
        let plainClient = try VNCClient(endpoint: DesktopEndpoint(bookmark: plainRecord),
                                        trustedRootDER: nil) { "secret12" }
        vncAssertDesktopError(try plainClient.connect(), .tlsFailed)
        plainClient.close()
        plain.wait()

        let tls = try VNCTLSLoopbackServer(updates: [])
        let other = try VNCTLSLoopbackServer(updates: [])
        let untrusted = try tls.makeClient(anchorDER: other.anchorDER)
        vncAssertDesktopError(try untrusted.connect(), .tlsFailed)
        untrusted.close()
    }

    func testSlowFragmentedLoopbackDecodesMixedEncodings() throws {
        let png = vncMakeTestPNG(width: 2, height: 2)
        let pngUpdate = vncFramebufferUpdate([
            vncRect(x: 0, y: 0, w: 2, h: 2, encoding: 7,
                    payload: [UInt8(0xA0)] + vncCompactLength(png.count) + png),
            vncRect(x: 2, y: 0, w: 2, h: 2, encoding: 7, payload: [0x80, 12, 34, 56])
        ])
        let secondUpdate = vncFramebufferUpdate([vncRect(x: 0, y: 0, w: 4, h: 4, encoding: 7,
                                                         payload: [0x80, 21, 22, 23])])
        let server = try VNCLoopbackServer(width: 4, height: 4, updates: [pngUpdate, secondUpdate],
                                           fragmentSize: 3, fragmentDelayMicroseconds: 250)
        let client = try server.makeClient()
        defer { client.close(); server.wait() }
        _ = try client.connect()
        let first = try client.nextFrame()
        let fillPixel: [UInt8] = [12, 34, 56, 255]
        XCTAssertEqual(Array(first.rgba[0..<32]), [255, 0, 0, 255, 0, 255, 0, 255] + fillPixel + fillPixel +
                       [0, 0, 255, 255, 255, 255, 0, 255] + fillPixel + fillPixel)
        XCTAssertEqual(Array(first.rgba[32..<64]), Array(repeating: 0, count: 32))
        let secondFrame = try client.nextFrame()
        XCTAssertEqual(Array(secondFrame.rgba.prefix(8)), [21, 22, 23, 255, 21, 22, 23, 255])
        client.close()
        server.wait()
        XCTAssertNil(server.failure)
    }

    func testLoopbackReconnectAfterAbnormalFrame() throws {
        let corrupt = vncFramebufferUpdate([vncRect(x: 3, y: 0, w: 2, h: 1, encoding: 0,
                                                    payload: [1, 2, 3, 0, 4, 5, 6, 0])])
        let fill = vncFramebufferUpdate([vncRect(x: 0, y: 0, w: 2, h: 2, encoding: 7,
                                                 payload: [0x80, 7, 77, 177])])
        let server = try VNCLoopbackServer(width: 2, height: 2, updates: [corrupt, fill],
                                           acceptCount: 2, closeAfterResponses: 2)
        let first = try server.makeClient()
        _ = try first.connect()
        vncAssertDesktopError(try first.nextFrame(), .invalidFrame)
        first.close()
        let second = try server.makeClient()
        defer { second.close() }
        XCTAssertEqual(try second.connect(), "VNC")
        let frame = try second.nextFrame()
        XCTAssertEqual(Array(frame.rgba), [7, 77, 177, 255, 7, 77, 177, 255,
                                           7, 77, 177, 255, 7, 77, 177, 255])
        vncAssertDesktopError(try second.nextFrame(), .closed)
        second.close()
        server.wait()
        XCTAssertNil(server.failure)
        XCTAssertEqual(server.requests.count, 2)
    }

    func testMixedSlowStream16bpp24bppTightPNGAndEXIF5To8() throws {
        var fb = Data(count: 4 * 2 * 4)

        // 16bpp RGB565 Raw：纯红、纯绿、纯蓝、纯黄，各占 2 像素。
        let rgb565 = VNCPixelFormat(bitsPerPixel: 16, depth: 16, bigEndian: false, trueColor: true,
                                    redMax: 31, greenMax: 63, blueMax: 31,
                                    redShift: 11, greenShift: 5, blueShift: 0)
        let raw16: [UInt8] = [0x00, 0xF8, 0x00, 0xF8,
                              0xE0, 0x07, 0xE0, 0x07,
                              0x1F, 0x00, 0x1F, 0x00,
                              0xE0, 0xFF, 0xE0, 0xFF]
        var reader16 = vncSlowReader(raw16, chunk: 1)
        try VNCEncodingDecoder(width: 4, height: 2, format: rgb565)
            .decodeRectangle(x: 0, y: 0, width: 4, height: 2, encoding: 0,
                             reader: &reader16, framebuffer: &fb)
        XCTAssertEqual(Array(fb), [255, 0, 0, 255, 255, 0, 0, 255, 0, 255, 0, 255, 0, 255, 0, 255,
                                   0, 0, 255, 255, 0, 0, 255, 255, 255, 255, 0, 255, 255, 255, 0, 255])

        // 24bpp RGB888 Raw 覆盖右侧两列，检验 3 字节像素读取。
        let rgb24 = VNCPixelFormat(bitsPerPixel: 24, depth: 24, bigEndian: false, trueColor: true,
                                   redMax: 255, greenMax: 255, blueMax: 255,
                                   redShift: 0, greenShift: 8, blueShift: 16)
        let raw24: [UInt8] = [10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120]
        var reader24 = vncSlowReader(raw24, chunk: 2)
        try VNCEncodingDecoder(width: 4, height: 2, format: rgb24)
            .decodeRectangle(x: 2, y: 0, width: 2, height: 2, encoding: 0,
                             reader: &reader24, framebuffer: &fb)
        XCTAssertEqual(Array(fb[8..<16]), [10, 20, 30, 255, 40, 50, 60, 255])
        XCTAssertEqual(Array(fb[24..<32]), [70, 80, 90, 255, 100, 110, 120, 255])

        let negotiated = VNCEncodingDecoder(width: 4, height: 2)
        // Tight PNG 写入左下 2×2。
        let png = vncMakeTestPNG(width: 2, height: 2)
        let pngWire = [UInt8(0xA0)] + vncCompactLength(png.count) + png
        var pngReader = vncSlowReader(pngWire, chunk: 3)
        try negotiated.decodeRectangle(x: 0, y: 0, width: 2, height: 2, encoding: 7,
                                       reader: &pngReader, framebuffer: &fb)
        XCTAssertEqual(Array(fb[0..<8]), [255, 0, 0, 255, 0, 255, 0, 255])
        XCTAssertEqual(Array(fb[16..<24]), [0, 0, 255, 255, 255, 255, 0, 255])

        // EXIF 5…8：2×2 象限（左上红、右上绿、左下蓝、右下黄）依次转置/旋转。
        let expectations: [(Int, [[UInt8]])] = [
            (5, [[255, 0, 0], [0, 0, 255], [0, 255, 0], [255, 255, 0]]),
            (6, [[0, 0, 255], [255, 0, 0], [255, 255, 0], [0, 255, 0]]),
            (7, [[255, 255, 0], [0, 255, 0], [0, 0, 255], [255, 0, 0]]),
            (8, [[0, 255, 0], [255, 255, 0], [255, 0, 0], [0, 0, 255]])
        ]
        for (orientation, corners) in expectations {
            let jpeg = vncMakeTestJPEG(width: 2, height: 2, orientation: orientation)
            let wire = [UInt8(0x90)] + vncCompactLength(jpeg.count) + jpeg
            var reader = vncSlowReader(wire, chunk: 4)
            try negotiated.decodeRectangle(x: 2, y: 0, width: 2, height: 2, encoding: 7,
                                           reader: &reader, framebuffer: &fb)
            let offsets = [8, 12, 24, 28]
            func sample(_ index: Int) -> [UInt8] {
                let offset = offsets[index]
                return Array(fb[offset..<(offset + 3)])
            }
            for (index, expected) in corners.enumerated() {
                let actual = sample(index)
                XCTAssertTrue(zip(actual, expected).allSatisfy { abs(Int($0) - Int($1)) <= 30 },
                              "EXIF \(orientation) 象限 \(index) 期望 \(expected)，实际 \(actual)")
            }
        }

        // 异常压缩流报 invalidFrame 后，带重置位的合法 Tight 矩形仍可正常解码。
        var bad = vncSlowReader([0x00, 2, 0x78, 0x9C], chunk: 1)
        vncAssertDesktopError(try negotiated.decodeRectangle(x: 0, y: 0, width: 4, height: 2,
                                                             encoding: 7, reader: &bad,
                                                             framebuffer: &fb), .invalidFrame)
        var recovered = vncSlowReader([0x80, 200, 100, 50], chunk: 1)
        try negotiated.decodeRectangle(x: 0, y: 0, width: 4, height: 2, encoding: 7,
                                       reader: &recovered, framebuffer: &fb)
        XCTAssertEqual(Array(fb.prefix(4)), [200, 100, 50, 255])
    }
}
