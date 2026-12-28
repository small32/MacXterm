import Foundation

/// 远端引导头决定的本地方向：B00 让本地 rz 接收，B01 让本地 sz 发送。
public enum ZModemDirection: Equatable, Sendable {
    case receive
    case send
}

enum ZModemStreamEvent: Equatable {
    case terminal(Data)
    case begin(direction: ZModemDirection, data: Data)
    case transfer(Data)
}

/// 纯字节分流状态机。空闲时只保留可能是引导头前缀的尾部字节；接管后原样放行直到 reset。
/// 会话结束后可进入尾包过滤窗：只吞掉可确认的 ZMODEM 控制尾包/中止序列，普通输出立即恢复渲染并结束窗口。
struct ZModemStreamRouter: Equatable {
    static let headerPrefix: [UInt8] = [0x2A, 0x2A, 0x18, 0x42, 0x30] // ** ZDLE B 0
    private enum Mode: Equatable {
        case idle
        case transfer
        case tail
    }
    private enum TailKind: Equatable {
        case hexFrame
        case zfin
        case controlFrame
        case overAndOut
        case abort
    }
    private enum TailAction: Equatable {
        case needMore
        case complete(consumed: Int, kind: TailKind)
        case guide(ZModemDirection)
        case ordinary
    }

    private(set) var direction: ZModemDirection?
    private(set) var pending: [UInt8] = []
    private var mode: Mode = .idle
    private var tailTiming = ZModemTailTiming.default
    private var tailContext = ZModemTailContext.receiveInterrupted
    private var tailStartedAt: TimeInterval = 0
    private var tailLastActivityAt: TimeInterval = 0
    private var lastTailKind: TailKind?
    private var abortRunActive = false

    var isTransferring: Bool { mode == .transfer && direction != nil }
    var isFilteringTail: Bool { mode == .tail }

    /// 下一次需要驱动过期检查的时刻；仅尾包过滤窗内存在。
    var tailDeadline: TimeInterval? {
        guard mode == .tail else { return nil }
        return min(tailLastActivityAt + tailTiming.quietInterval,
                   tailStartedAt + tailTiming.maximumWindow)
    }

    /// 兼容既有调用：无时钟参数时按 0 处理（空闲/接管路径不依赖时间）。
    mutating func consume(_ data: Data) -> [ZModemStreamEvent] {
        consume(data, at: 0)
    }

    mutating func consume(_ data: Data, at now: TimeInterval) -> [ZModemStreamEvent] {
        guard !data.isEmpty else { return [] }
        switch mode {
        case .transfer:
            return [.transfer(data)]
        case .idle:
            return consumeIdle([UInt8](data))
        case .tail:
            tailLastActivityAt = now
            return consumeTail([UInt8](data), at: now)
        }
    }

    /// 本地会话刚结束时调用：方向立即解除，但远端可能迟到/重传的 ZFIN、OO、CAN 序列在窗口内被过滤。
    mutating func beginTailFilter(at now: TimeInterval,
                                  timing: ZModemTailTiming = .default,
                                  context: ZModemTailContext = .receiveInterrupted) {
        mode = .tail
        direction = nil
        pending.removeAll(keepingCapacity: false)
        tailTiming = timing
        tailContext = context
        tailStartedAt = now
        tailLastActivityAt = now
        lastTailKind = nil
        abortRunActive = false
    }

    /// 驱动静默/最长窗口。未到期限返回空；到期后把仍未确认的候选按普通文本放行并回到空闲。
    mutating func expireTail(at now: TimeInterval) -> [ZModemStreamEvent] {
        guard mode == .tail else { return [] }
        guard let deadline = tailDeadline, now >= deadline else { return [] }
        var events: [ZModemStreamEvent] = []
        while mode == .tail, !pending.isEmpty {
            switch classifyTail(pending, atEnd: true) {
            case .complete(let consumed, let kind):
                let drop = min(max(1, consumed), pending.count)
                pending.removeFirst(drop)
                lastTailKind = kind
                if kind == .abort { abortRunActive = true }
                tailLastActivityAt = now
            case .guide:
                pending.removeAll(keepingCapacity: false)
                finishTail()
                return events
            case .needMore, .ordinary:
                let raw = Data(pending)
                pending.removeAll(keepingCapacity: false)
                finishTail()
                // 超时仍未确认的候选按普通终端的原始字节放行，不再经过空闲态引导头缓冲，避免又滞留 `**` 等后缀。
                events.append(.terminal(raw))
                return events
            }
        }
        finishTail()
        return events
    }

    mutating func reset() {
        mode = .idle
        direction = nil
        pending.removeAll(keepingCapacity: false)
        lastTailKind = nil
        abortRunActive = false
    }

    private mutating func finishTail() {
        mode = .idle
        direction = nil
        pending.removeAll(keepingCapacity: false)
        lastTailKind = nil
        abortRunActive = false
    }

    // MARK: - Idle / guide header detection

    private static let idleHeaderPrefix = ZModemStreamRouter.headerPrefix

    private mutating func consumeIdle(_ bytes: [UInt8]) -> [ZModemStreamEvent] {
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
                    mode = .transfer
                    var frame = Data(pending)
                    if index < bytes.count { frame.append(contentsOf: bytes[index...]) }
                    pending.removeAll(keepingCapacity: false)
                    if !terminal.isEmpty { events.append(.terminal(terminal)) }
                    events.append(.begin(direction: direction, data: frame))
                    return events
                }
                flushMismatch(into: &terminal)
            } else if !Self.idleHeaderPrefix.starts(with: pending) {
                flushMismatch(into: &terminal)
            }
        }
        if !terminal.isEmpty { events.append(.terminal(terminal)) }
        return events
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

    // MARK: - Tail filter

    private static let cr: UInt8 = 0x0D
    private static let lf: UInt8 = 0x0A
    private static let zpad: UInt8 = 0x2A
    private static let zdle: UInt8 = 0x18
    private static let backspace: UInt8 = 0x08
    private static let zbin: UInt8 = 0x41   // 'A'
    private static let zhex: UInt8 = 0x42   // 'B'
    private static let zbin32: UInt8 = 0x43 // 'C'
    private static let bigO: UInt8 = 0x4F
    private static let xon: UInt8 = 0x11
    private static let highNewline: UInt8 = 0x8A

    private mutating func consumeTail(_ bytes: [UInt8], at now: TimeInterval) -> [ZModemStreamEvent] {
        var events: [ZModemStreamEvent] = []
        var index = 0
        while true {
            if pending.isEmpty {
                guard index < bytes.count else { break }
                pending.append(bytes[index])
                index += 1
            }
            switch classifyTail(pending, atEnd: false) {
            case .needMore:
                guard index < bytes.count else {
                    tailLastActivityAt = now
                    return events
                }
                pending.append(bytes[index])
                index += 1
            case .complete(let consumed, let kind):
                let drop = min(max(1, consumed), pending.count)
                pending.removeFirst(drop)
                lastTailKind = kind
                abortRunActive = (kind == .abort)
                tailLastActivityAt = now
            case .guide(let direction):
                var frame = Data(pending)
                if index < bytes.count { frame.append(contentsOf: bytes[index...]) }
                pending.removeAll(keepingCapacity: false)
                mode = .transfer
                self.direction = direction
                tailTiming = .default
                lastTailKind = nil
                abortRunActive = false
                events.append(.begin(direction: direction, data: frame))
                return events
            case .ordinary:
                let raw = pending + bytes[index...]
                pending.removeAll(keepingCapacity: false)
                finishTail()
                events.append(contentsOf: consumeIdle(raw))
                return events
            }
        }
        tailLastActivityAt = now
        return events
    }

    /// 无 ZFIN 前导的孤立 `OO` 尾部启发式：后续可打印文本必须以常见提示符结尾（`$ `、`% `、`# `、`> `）。
    private static func looksLikeShellPrompt(_ text: [UInt8]) -> Bool {
        guard !text.isEmpty, text.last == 0x20, text.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) else { return false }
        let suffixes: [[UInt8]] = [Array("$ ".utf8), Array("% ".utf8), Array("# ".utf8), Array("> ".utf8)]
        return suffixes.contains { suffix in
            text.count >= suffix.count && text.suffix(suffix.count).elementsEqual(suffix)
        }
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    private static func isTrailer(_ byte: UInt8) -> Bool {
        byte == 0x0D || byte == 0x0A || byte == 0x8A || byte == 0x11
    }

    private static func isHardTrailer(_ byte: UInt8) -> Bool {
        byte == 0x0D || byte == 0x0A || byte == 0x8A
    }

    private func classifyTail(_ p: [UInt8], atEnd: Bool) -> TailAction {
        guard let first = p.first else { return .needMore }
        switch first {
        case Self.zpad:
            return classifyStar(p, atEnd: atEnd)
        case Self.bigO:
            return classifyOverAndOut(p, atEnd: atEnd)
        case Self.zdle, Self.backspace:
            return classifyAbortRun(p)
        default:
            return .ordinary
        }
    }

    private func classifyStar(_ p: [UInt8], atEnd: Bool) -> TailAction {
        if p.count == 1 { return .needMore }
        guard p[1] == Self.zpad else { return .ordinary }
        if p.count == 2 { return .needMore }
        let third = p[2]
        if third == Self.zdle { return classifyZPAD(p, atEnd: atEnd) }
        if Self.isHexDigit(third) { return classifyBareZFIN(p, atEnd: atEnd) }
        return .ordinary
    }

    /// `**\x18B` 十六进制帧、`**\x18A`/`C` 二进制 ZFIN（type 0x08）以及新的 B00/B01 引导头。
    private func classifyZPAD(_ p: [UInt8], atEnd: Bool) -> TailAction {
        guard p.count >= 4 else { return .needMore }
        let kind = p[3]
        if kind == Self.zhex { return classifyHexHeader(p, atEnd: atEnd) }
        if kind == Self.zbin || kind == Self.zbin32 {
            guard p.count >= 5 else { return .needMore }
            // 只吞明确的 ZFIN(type 0x08) 二进制尾帧，避免把普通文本里的 **+DEL 误判成数据帧。
            guard p[4] == 0x08 else { return .ordinary }
            let total = kind == Self.zbin ? 7 : 9
            if p.count < total { return atEnd ? .ordinary : .needMore }
            return .complete(consumed: total, kind: .zfin)
        }
        return .ordinary
    }

    private func classifyHexHeader(_ p: [UInt8], atEnd: Bool) -> TailAction {
        guard p.count >= 5 else { return .needMore }
        var cursor = 4
        while cursor < p.count, Self.isHexDigit(p[cursor]), cursor - 4 <= 32 { cursor += 1 }
        let hexCount = cursor - 4
        if hexCount > 32 { return .ordinary }
        if hexCount >= 2 {
            let high = Self.hexValue(p[4])
            let low = Self.hexValue(p[5])
            let type = (high << 4) | low
            if type == 0x00 || type == 0x01 {
                // 新引导头立即开始新会话；pending 只包含 **\x18B0x 六个字节。
                return .guide(type == 0x00 ? .receive : .send)
            }
        }
        if cursor == p.count {
            // 仍是连续十六进制载荷：需要等到终止符或更多字节。
            return atEnd ? .ordinary : .needMore
        }
        // 载荷必须完整且后面紧跟 CR/LF/0x8a 类终止符；允许少量 XON 等尾随控制。
        guard hexCount >= 6, Self.isTrailer(p[cursor]) else { return .ordinary }
        var end = cursor
        while end < p.count, Self.isTrailer(p[end]), end - cursor < 4 { end += 1 }
        if end == cursor { return .ordinary }
        if end == p.count {
            if atEnd {
                guard (cursor..<end).contains(where: { Self.isHardTrailer(p[$0]) }) else { return .ordinary }
                let type = (Self.hexValue(p[4]) << 4) | Self.hexValue(p[5])
                return .complete(consumed: end, kind: type == 0x08 ? .zfin : .controlFrame)
            }
            return .needMore
        }
        // 后面已有非尾随字节：此时可确认整帧结束，剩余字节留给下一轮重新判定。
        guard (cursor..<end).contains(where: { Self.isHardTrailer(p[$0]) }) else { return .ordinary }
        let type = (Self.hexValue(p[4]) << 4) | Self.hexValue(p[5])
        return .complete(consumed: end, kind: type == 0x08 ? .zfin : .controlFrame)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8 {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return 0
        }
    }

    /// 兼容 ZDLE/B 被剥离后只剩 `**0800000000022d` 的显示形态；只接受 ZFIN(08) 且恰好 14 位 hex。
    private func classifyBareZFIN(_ p: [UInt8], atEnd: Bool) -> TailAction {
        let payloadStart = 2
        let required = 14
        var cursor = payloadStart
        while cursor < p.count, Self.isHexDigit(p[cursor]), cursor - payloadStart < required { cursor += 1 }
        let count = cursor - payloadStart
        if cursor < p.count, Self.isHexDigit(p[cursor]) {
            // 超过 14 位仍连续 hex，属于普通文本。
            return .ordinary
        }
        if count < 2 {
            if cursor == p.count && !atEnd { return .needMore }
            return .ordinary
        }
        guard p[2] == 0x30, p[3] == 0x38 else { return .ordinary }
        if count < required {
            if cursor == p.count && !atEnd { return .needMore }
            return .ordinary
        }
        let frameEnd = payloadStart + required
        if p.count == frameEnd {
            return atEnd ? .complete(consumed: frameEnd, kind: .zfin) : .needMore
        }
        if Self.isTrailer(p[frameEnd]) {
            var end = frameEnd
            while end < p.count, Self.isTrailer(p[end]), end - frameEnd < 4 { end += 1 }
            if end == p.count {
                if atEnd { return .complete(consumed: end, kind: .zfin) }
                return .needMore
            }
            return .complete(consumed: end, kind: .zfin)
        }
        // 无换行的裸形态只有在后面直接跟 over-and-out 时才当作协议帧，避免误吞 `**08…**` 之类的正文。
        if p[frameEnd] == Self.bigO {
            return .complete(consumed: frameEnd, kind: .zfin)
        }
        return .ordinary
    }

    private func classifyOverAndOut(_ p: [UInt8], atEnd: Bool) -> TailAction {
        if p.count == 1 { return .needMore }
        guard p[1] == Self.bigO else { return .ordinary }
        if lastTailKind == .zfin {
            return .complete(consumed: 2, kind: .overAndOut)
        }
        guard tailContext.allowsStandaloneOverAndOut,
              lastTailKind == nil || lastTailKind == .overAndOut else {
            return .ordinary
        }
        if p.count == 2 {
            return atEnd ? .complete(consumed: 2, kind: .overAndOut) : .needMore
        }
        // 孤立 OO 可能是远端迟到的 over-and-out，也可能是 ls 输出的文件名。先看紧跟的字节：
        // 换行/空白说明是普通文本；ESC 等控制字节说明是 shell 恢复后的提示符控制序列；
        // 连续可打印字节暂存到换行（普通文本）或静默到期（OO 为尾包、其余照常显示）。
        let next = p[2]
        if next == Self.cr || next == Self.lf || next == 0x20 || next == 0x09 {
            return .ordinary
        }
        if next < 0x20 || next == 0x7F {
            return .complete(consumed: 2, kind: .overAndOut)
        }
        if atEnd {
            // 超时仍只有 OO + 可打印文本：仅当剩余部分像 shell 提示符（如 "user@host$ "）才把 OO 当尾包；
            // 无换行的普通正文（如 "OOPS"）必须整体放行，不能吞掉开头两个字母。
            return Self.looksLikeShellPrompt(Array(p[2...])) ? .complete(consumed: 2, kind: .overAndOut) : .ordinary
        }
        for byte in p[2...] {
            if byte == Self.cr || byte == Self.lf { return .ordinary }
            if byte == Self.zdle || byte == Self.backspace { break }
            if byte < 0x20 || byte == 0x7F {
                return .complete(consumed: 2, kind: .overAndOut)
            }
        }
        return .needMore
    }

    private func classifyAbortRun(_ p: [UInt8]) -> TailAction {
        if abortRunActive {
            var run = 0
            while run < p.count, p[run] == Self.zdle || p[run] == Self.backspace { run += 1 }
            if run == 0 { return .ordinary }
            return .complete(consumed: run, kind: .abort)
        }
        if p[0] == Self.zdle {
            var can = 0
            while can < p.count, p[can] == Self.zdle { can += 1 }
            if can == p.count {
                if can >= 4 { return .complete(consumed: can, kind: .abort) }
                return .needMore
            }
            if can >= 4 { return .complete(consumed: can, kind: .abort) }
            return .ordinary
        }
        var bs = 0
        while bs < p.count, p[bs] == Self.backspace { bs += 1 }
        if bs == p.count {
            if bs >= 8 { return .complete(consumed: bs, kind: .abort) }
            return .needMore
        }
        if bs >= 8 { return .complete(consumed: bs, kind: .abort) }
        return .ordinary
    }
}
