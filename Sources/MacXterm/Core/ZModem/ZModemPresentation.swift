import Foundation

/// 自动传输的用户可见阶段。
public enum ZModemTransferPhase: Equatable, Sendable {
    case active
    case completed
    case cancelled
    case failed
    case awaitingConfirmation
}

/// 终端视图、状态栏与完成提示共享的传输摘要：以主传输文件为中心，不暴露双向协议字节数。
public struct ZModemTransferSummary: Equatable, Sendable {
    public let direction: ZModemDirection
    public let fileName: String?
    /// 主方向已传输字节：接收=本地已接收的协议负载，发送=本地引擎发出的字节。
    public let transferredBytes: Int
    /// 发送方向本地文件大小（若可读）；接收方向为 nil，未知文件名/大小以完成结果为准。
    public let expectedBytes: Int?
    /// 授权/请求绑定的目标（如 user@host:port 或本地终端），用于确认与完成提示。
    public let destination: String
    public let phase: ZModemTransferPhase
}

/// 规范化 lrzsz 等待提示：扫描整块中的每一处精确文案，剥离其后陈旧 `%` 并补换行；
/// 所有未识别字节原样透传，不吞普通终端文本。
enum ZModemKnownOutput {
    static let waiting = Data("rz (lrz) waiting to receive.".utf8)

    static func cleaning(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        let needle = [UInt8](waiting)
        let bytes = [UInt8](data)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        var cursor = 0
        while cursor < bytes.count {
            if cursor + needle.count <= bytes.count,
               Array(bytes[cursor..<(cursor + needle.count)]) == needle {
                out.append(contentsOf: bytes[index..<cursor])
                out.append(contentsOf: needle)
                index = cursor + needle.count
                cursor = index
                if cursor < bytes.count, bytes[cursor] == 0x25 {
                    cursor += 1
                    index = cursor
                }
                if cursor >= bytes.count || (bytes[cursor] != 0x0A && bytes[cursor] != 0x0D) {
                    out.append(0x0A)
                }
                continue
            }
            cursor += 1
        }
        if index < bytes.count { out.append(contentsOf: bytes[index...]) }
        return Data(out)
    }

    /// 仅暂存 ≥4 字节且为 waiting 前缀的块尾，避免把普通文本末尾单个 `r` 滞留。
    static func pendingSuffixLength(_ data: Data, minimum: Int = 4) -> Int {
        let needle = waiting
        for length in stride(from: min(needle.count, data.count), through: minimum, by: -1) {
            if data.suffix(length).elementsEqual(needle.prefix(length)) { return length }
        }
        return 0
    }
}

/// 跨块渲染路径用的有界暂存器：最多持有 waiting 长度-1 字节，且只持有 ≥4 字节候选前缀。
struct ZModemKnownOutputPending {
    private var pending = Data()

    mutating func consume(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        var combined = pending
        combined.append(data)
        pending.removeAll(keepingCapacity: false)
        let keep = ZModemKnownOutput.pendingSuffixLength(combined)
        let flushEnd = combined.index(combined.endIndex, offsetBy: -keep)
        let flushed = ZModemKnownOutput.cleaning(Data(combined[..<flushEnd]))
        pending = Data(combined[flushEnd...])
        return flushed
    }

    mutating func flush() -> Data {
        defer { pending.removeAll(keepingCapacity: false) }
        return ZModemKnownOutput.cleaning(pending)
    }
}
