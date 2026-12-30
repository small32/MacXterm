import Foundation
import XCTest
@testable import MacXterm

/// SFTP 上传/下载的最近传输记录：成功/失败/取消标记、安全重试条件、按传输 ID 去重，
/// 以及「仅定位真实存在的本地文件」的展示规则。
final class SFTPTransferHistoryTests: XCTestCase {
    /// 创建独立的临时文件（已落盘）；返回的清理闭包删除整个临时目录。
    private func tempFile(named name: String) -> (url: URL, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-sftp-history-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(name)
        try? Data([1]).write(to: file)
        return (file, { try? FileManager.default.removeItem(at: dir) })
    }

    private func sftpRecord(direction: MXTransferRecord.Direction, phase: MXTransferRecord.Phase,
                            localURL: URL, remotePath: String,
                            transferID: UUID = UUID(), connectionID: UUID = UUID(),
                            bytes: Int = 1024) -> MXTransferRecord {
        MXTransferRecord(direction: direction, phase: phase, fileName: localURL.lastPathComponent,
                         destination: remotePath, transferredBytes: bytes,
                         files: [localURL],
                         sftp: SFTPTransferIntent(connectionID: connectionID, transferID: transferID,
                                                  isDirectory: false, remotePath: remotePath,
                                                  localPath: localURL.path),
                         transferID: transferID)
    }

    func testSftpRecordFlagsAndMenuTitle() {
        let (source, cleanup) = tempFile(named: "a.bin")
        defer { cleanup() }
        let failed = sftpRecord(direction: .sftpUpload, phase: .failed,
                                localURL: source, remotePath: "/remote/a.bin")
        XCTAssertTrue(failed.canRetrySftp)
        XCTAssertFalse(failed.canRetrySend, "SFTP 记录不得复用 ZModem 重试入口")
        XCTAssertTrue(failed.canReveal, "源文件真实存在时上传记录可定位原文件")
        XCTAssertTrue(failed.menuTitle.contains("SFTP 上传"))
        XCTAssertTrue(failed.menuTitle.contains("失败"))

        let completed = sftpRecord(direction: .sftpDownload, phase: .completed,
                                   localURL: source, remotePath: "/remote/a.bin")
        XCTAssertFalse(completed.canRetrySftp, "成功完成的传输不再提供重试")
        XCTAssertTrue(completed.canReveal)
        XCTAssertTrue(completed.menuTitle.contains("SFTP 下载"))

        let cancelled = sftpRecord(direction: .sftpUpload, phase: .cancelled,
                                   localURL: source, remotePath: "/remote/a.bin")
        XCTAssertTrue(cancelled.canRetrySftp)

        // 没有保留源目标参数的 SFTP 记录不可重试。
        let stripped = MXTransferRecord(direction: failed.direction, phase: failed.phase,
                                        fileName: failed.fileName, destination: failed.destination,
                                        transferredBytes: failed.transferredBytes, files: failed.files)
        XCTAssertFalse(stripped.canRetrySftp)
        XCTAssertFalse(stripped.canRetrySend)
    }

    func testUploadRevealDisappearsWhenSourceDeleted() {
        let (source, cleanup) = tempFile(named: "upload.bin")
        defer { cleanup() }
        try? Data([1]).write(to: source)
        let record = sftpRecord(direction: .sftpUpload, phase: .failed,
                                localURL: source, remotePath: "/remote/upload.bin")
        XCTAssertTrue(record.canReveal)
        try? FileManager.default.removeItem(at: source)
        XCTAssertFalse(record.canReveal, "源文件已删除后不得再定位")
    }

    func testFailedDownloadNeverRevealsMissingOrStaleTarget() {
        let (target, cleanup) = tempFile(named: "download.bin")
        defer { cleanup() }
        // 失败下载且目标已被清理：路径不存在，不得定位。
        try? FileManager.default.removeItem(at: target)
        let missing = sftpRecord(direction: .sftpDownload, phase: .failed,
                                 localURL: target, remotePath: "/remote/download.bin")
        XCTAssertFalse(missing.canReveal)
        // 目标路径仍是旧文件：失败/取消的下载不得展示旧目标。
        try? Data([1]).write(to: target)
        let stale = sftpRecord(direction: .sftpDownload, phase: .failed,
                               localURL: target, remotePath: "/remote/download.bin")
        XCTAssertFalse(stale.canReveal, "下载失败不得定位旧目标")
        let cancelled = sftpRecord(direction: .sftpDownload, phase: .cancelled,
                                   localURL: target, remotePath: "/remote/download.bin")
        XCTAssertFalse(cancelled.canReveal, "下载取消不得定位旧目标")
        // 成功完成且文件真实存在才可定位。
        let done = sftpRecord(direction: .sftpDownload, phase: .completed,
                              localURL: target, remotePath: "/remote/download.bin")
        XCTAssertTrue(done.canReveal)
    }

    func testDedupReplacesOnlySameTransferID() {
        let history = MXTransferHistory()
        let transferID = UUID()
        let local = URL(fileURLWithPath: "/local/a.bin")
        history.add(sftpRecord(direction: .sftpUpload, phase: .failed, localURL: local,
                               remotePath: "/remote/a.bin", transferID: transferID, bytes: 1024))
        let updated = history.add(sftpRecord(direction: .sftpUpload, phase: .failed, localURL: local,
                                             remotePath: "/remote/a.bin", transferID: transferID, bytes: 2048))
        XCTAssertEqual(history.records.count, 1, "同一次传输操作重复记录必须去重")
        XCTAssertEqual(history.records.first?.transferredBytes, 2048)
        XCTAssertEqual(history.records.first?.id, updated.id)
    }

    func testExplicitRetryIsSeparateRecord() {
        let history = MXTransferHistory()
        let connectionID = UUID()
        let local = URL(fileURLWithPath: "/local/a.bin")
        let original = history.add(sftpRecord(direction: .sftpUpload, phase: .failed, localURL: local,
                                              remotePath: "/remote/a.bin", connectionID: connectionID))
        // 用户明确重试：新传输 ID，即使内容完全相同也不得与原尝试合并。
        let retry = history.add(sftpRecord(direction: .sftpUpload, phase: .failed, localURL: local,
                                           remotePath: "/remote/a.bin", connectionID: connectionID))
        XCTAssertEqual(history.records.count, 2)
        XCTAssertNotEqual(original.transferID, retry.transferID)
        XCTAssertEqual(history.records.first?.transferID, retry.transferID)
        XCTAssertEqual(history.records.last?.transferID, original.transferID)
    }

    func testIntentIdentityIncludesConnectionID() {
        let transferID = UUID()
        let base = SFTPTransferIntent(connectionID: UUID(), transferID: transferID,
                                      isDirectory: false, remotePath: "/remote/a.bin", localPath: "/local/a.bin")
        let same = SFTPTransferIntent(connectionID: base.connectionID, transferID: transferID,
                                      isDirectory: false, remotePath: "/remote/a.bin", localPath: "/local/a.bin")
        let otherConnection = SFTPTransferIntent(connectionID: UUID(), transferID: transferID,
                                                 isDirectory: false, remotePath: "/remote/a.bin", localPath: "/local/a.bin")
        XCTAssertEqual(base, same)
        XCTAssertNotEqual(base, otherConnection, "不同连接上的同名路径不是同一次传输")
    }

    func testRecordsCapAndLookupAndClear() {
        let history = MXTransferHistory()
        let local = URL(fileURLWithPath: "/local/a.bin")
        var last: MXTransferRecord?
        for _ in 0...(MXTransferHistory.maxRecords + 5) {
            last = history.add(sftpRecord(direction: .sftpDownload, phase: .completed,
                                          localURL: local, remotePath: "/remote/a.bin"))
        }
        XCTAssertEqual(history.records.count, MXTransferHistory.maxRecords)
        XCTAssertNotNil(last.flatMap { history.record(id: $0.id) })
        history.clear()
        XCTAssertTrue(history.records.isEmpty)
    }
}
