import Foundation

/// 远端引导头决定的本地方向：B00 让本地 rz 接收，B01 让本地 sz 发送。
enum ZModemDirection: Equatable, Sendable {
    case receive
    case send
}

enum ZModemStreamEvent: Equatable {
    case terminal(Data)
    case begin(direction: ZModemDirection, data: Data)
    case transfer(Data)
}

/// 纯字节分流状态机。只在空闲时保留可能是引导头前缀的尾部字节；接管后原样放行直到 reset。
struct ZModemStreamRouter: Equatable {
    static let headerPrefix: [UInt8] = [0x2A, 0x2A, 0x18, 0x42, 0x30] // ** ZDLE B 0
    private(set) var direction: ZModemDirection?
    private(set) var pending: [UInt8] = []

    var isTransferring: Bool { direction != nil }

    mutating func consume(_ data: Data) -> [ZModemStreamEvent] {
        guard !data.isEmpty else { return [] }
        if direction != nil { return [.transfer(data)] }

        let bytes = [UInt8](data)
        var events: [ZModemStreamEvent] = []
        var terminal = Data()
        var index = 0
        while index < bytes.count {
            if pending.isEmpty {
                guard let star = bytes[index...].firstIndex(of: 0x2A) else {
                    terminal.append(contentsOf: bytes[index...])
                    break
                }
                if star > index { terminal.append(contentsOf: bytes[index..<star]) }
                index = star
            }
            pending.append(bytes[index])
            index += 1
            if pending.count == 6 {
                if pending[5] == 0x30 || pending[5] == 0x31 {
                    let direction: ZModemDirection = pending[5] == 0x30 ? .receive : .send
                    self.direction = direction
                    var frame = Data(pending)
                    if index < bytes.count { frame.append(contentsOf: bytes[index...]) }
                    pending.removeAll(keepingCapacity: false)
                    if !terminal.isEmpty { events.append(.terminal(terminal)) }
                    events.append(.begin(direction: direction, data: frame))
                    return events
                }
                flushMismatch(into: &terminal)
            } else if !Self.headerPrefix.starts(with: pending) {
                flushMismatch(into: &terminal)
            }
        }
        if !terminal.isEmpty { events.append(.terminal(terminal)) }
        return events
    }

    mutating func reset() {
        direction = nil
        pending.removeAll(keepingCapacity: false)
    }

    private mutating func flushMismatch(into terminal: inout Data) {
        let keep = Self.longestRetainedSuffix(of: pending)
        let flushCount = pending.count - keep
        if flushCount > 0 {
            terminal.append(contentsOf: pending.prefix(flushCount))
            pending.removeFirst(flushCount)
        }
    }

    private static func longestRetainedSuffix(of buffer: [UInt8]) -> Int {
        for length in stride(from: min(buffer.count, headerPrefix.count), through: 1, by: -1) {
            if buffer.suffix(length).elementsEqual(headerPrefix.prefix(length)) { return length }
        }
        return 0
    }
}
