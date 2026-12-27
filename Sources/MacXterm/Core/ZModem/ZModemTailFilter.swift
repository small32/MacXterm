import Foundation

/// 尾包过滤窗时长。quiet 为最后一次尾包字节后的静默期，maximum 为从会话结束起的最长窗口。
struct ZModemTailTiming: Equatable, Sendable {
    var quietInterval: TimeInterval
    var maximumWindow: TimeInterval

    init(quietInterval: TimeInterval = 0.6, maximumWindow: TimeInterval = 1.5) {
        self.quietInterval = quietInterval
        self.maximumWindow = maximumWindow
    }

    static let `default` = ZModemTailTiming()
}

/// 会话结束时的方向/结果提示，只用于判断无 ZFIN 前导的孤立 OO 是否可能是协议尾包。
enum ZModemTailContext: Equatable, Sendable {
    case receiveCompleted
    case receiveInterrupted
    case sendCompleted
    case sendInterrupted

    var allowsStandaloneOverAndOut: Bool { self == .receiveCompleted }
}
