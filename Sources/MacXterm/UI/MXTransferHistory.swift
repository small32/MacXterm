import Foundation

/// 面向状态栏与菜单展示的最近文件传输记录；只保存路径与摘要，不保存凭据。
public struct MXTransferRecord: Equatable, Sendable {
    public enum Direction: String, Sendable {
        case zmodemReceive = "ZModem 接收"
        case zmodemSend = "ZModem 发送"
        case sftpUpload = "SFTP 上传"
        case sftpDownload = "SFTP 下载"
    }

    public enum Phase: String, Sendable {
        case completed = "完成"
        case cancelled = "已取消"
        case failed = "失败"
    }

    public let id: UUID
    public let date: Date
    public let direction: Direction
    public let phase: Phase
    public let fileName: String?
    public let destination: String
    public let paneID: UUID?
    public let transferredBytes: Int
    public let expectedBytes: Int?
    public let files: [URL]
    public let detail: String

    public init(id: UUID = UUID(), date: Date = Date(), direction: Direction, phase: Phase,
                fileName: String?, destination: String, transferredBytes: Int,
                expectedBytes: Int? = nil, files: [URL] = [], detail: String = "",
                paneID: UUID? = nil) {
        self.id = id
        self.date = date
        self.direction = direction
        self.phase = phase
        self.fileName = fileName
        self.destination = destination
        self.paneID = paneID
        self.transferredBytes = transferredBytes
        self.expectedBytes = expectedBytes
        self.files = files
        self.detail = detail
    }

    public var menuTitle: String {
        let name = fileName ?? "未知文件"
        return "\(direction.rawValue) \(phase.rawValue) · \(name) · \(destination)"
    }

    public var canReveal: Bool { !files.isEmpty }

    /// 只有 ZModem 发送且源文件仍存在时可一键重试授权。
    public var canRetrySend: Bool {
        direction == .zmodemSend && phase != .completed && fileName != nil
    }
}

public final class MXTransferHistory: @unchecked Sendable {
    public static let shared = MXTransferHistory()
    public static let maxRecords = 30

    private let lock = NSLock()
    private var stored: [MXTransferRecord] = []

    public init() {}

    @discardableResult
    public func add(_ record: MXTransferRecord) -> MXTransferRecord {
        lock.lock()
        stored.insert(record, at: 0)
        if stored.count > Self.maxRecords { stored = Array(stored.prefix(Self.maxRecords)) }
        lock.unlock()
        return record
    }

    public var records: [MXTransferRecord] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    public func record(id: UUID) -> MXTransferRecord? {
        lock.lock()
        defer { lock.unlock() }
        return stored.first { $0.id == id }
    }

    public func clear() {
        lock.lock()
        stored.removeAll()
        lock.unlock()
    }
}
