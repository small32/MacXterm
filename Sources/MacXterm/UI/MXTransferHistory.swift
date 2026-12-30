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
    /// SFTP 传输的安全重试参数：复用原连接、源与目标固定不变。
    public let sftp: SFTPTransferIntent?
    /// 一次传输操作的标识：同一次操作重复记录时按此去重；用户重试产生新标识，是独立记录。
    public let transferID: UUID

    public init(id: UUID = UUID(), date: Date = Date(), direction: Direction, phase: Phase,
                fileName: String?, destination: String, transferredBytes: Int,
                expectedBytes: Int? = nil, files: [URL] = [], detail: String = "",
                paneID: UUID? = nil, sftp: SFTPTransferIntent? = nil, transferID: UUID = UUID()) {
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
        self.sftp = sftp
        self.transferID = transferID
    }

    public var menuTitle: String {
        let name = fileName ?? "未知文件"
        return "\(direction.rawValue) \(phase.rawValue) · \(name) · \(destination)"
    }

    /// 只允许定位真实存在的本地文件：下载未完成时目标可能不存在或仍是旧文件，绝不定位；
    /// 上传与 ZModem 记录仅在源文件仍存在时可定位。
    public var canReveal: Bool {
        guard !files.isEmpty else { return false }
        if direction == .sftpDownload, phase != .completed { return false }
        return files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// 只有 ZModem 发送且源文件仍存在时可一键重试授权。
    public var canRetrySend: Bool {
        direction == .zmodemSend && phase != .completed && fileName != nil
    }

    /// SFTP 上传/下载未成功完成且保留了源目标参数时，可在原连接上按原源目标重试。
    public var canRetrySftp: Bool {
        (direction == .sftpUpload || direction == .sftpDownload) && phase != .completed && sftp != nil
    }
}

/// 一次 SFTP 传输的源与目标：上传时 localPath 是源文件、remotePath 是目标目录；
/// 下载时 remotePath 是源文件（或源目录）、localPath 是本地目标路径。
public struct SFTPTransferIntent: Equatable, Sendable {
    /// 传输所在连接会话的标识：每次连接随机生成，区分不同连接上的同名路径。
    public let connectionID: UUID
    /// 本次传输操作的标识：每次上传/下载生成一个；用户重试生成新的，绝不与原尝试合并。
    public let transferID: UUID
    public let isDirectory: Bool
    public let remotePath: String
    public let localPath: String

    public init(connectionID: UUID, transferID: UUID, isDirectory: Bool, remotePath: String, localPath: String) {
        self.connectionID = connectionID
        self.transferID = transferID
        self.isDirectory = isDirectory
        self.remotePath = remotePath
        self.localPath = localPath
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
        // 去重按传输 ID：同一次操作重复记录时原位替换；不同 ID（含用户重试的新尝试）各自成条。
        if let index = stored.firstIndex(where: { $0.transferID == record.transferID }) {
            stored[index] = record
        } else {
            stored.insert(record, at: 0)
        }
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