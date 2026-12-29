import XCTest
@testable import MacXterm

private actor AttrsPeer: SftpProcessTransport {
    let attributes: SFTPFileAttributes
    let bytes: Data
    private var readCount = 0

    init(attributes: SFTPFileAttributes, bytes: Data) {
        self.attributes = attributes
        self.bytes = bytes
    }

    nonisolated func send(_ frame: Data) {}
    nonisolated func abandon(id: UInt32) {}
    nonisolated func close() {}
    func waitVersion() async throws {}

    func request(id: UInt32, frame: Data) async throws -> SFTPResponse {
        guard let (packet, _) = SFTPWire.decodeFrame(from: frame) else { throw SftpError.ioError("无法解析请求") }
        switch packet.type {
        case .lstat:
            return .attrs(id: id, attributes: attributes)
        case .open, .opendir:
            return .handle(id: id, handle: Data([1]))
        case .read:
            readCount += 1
            if readCount == 1 { return .data(id: id, data: bytes) }
            return .status(id: id, code: .eof, message: "")
        case .close:
            return .status(id: id, code: .ok, message: "")
        default:
            return .status(id: id, code: .ok, message: "")
        }
    }
}

/// part 路径已存在空临时文件但 OPEN 被拒的传输对端；记录收到的 REMOVE 路径。
private actor OpenFailPeer: SftpProcessTransport {
    private(set) var removedPaths: [String] = []
    let resume: Bool
    private var openedPrefix = false

    init(resume: Bool = false) { self.resume = resume }

    nonisolated func send(_ frame: Data) {}
    nonisolated func abandon(id: UInt32) {}
    nonisolated func close() {}
    func waitVersion() async throws {}

    func request(id: UInt32, frame: Data) async throws -> SFTPResponse {
        guard let (packet, _) = SFTPWire.decodeFrame(from: frame) else { throw SftpError.ioError("无法解析请求") }
        switch packet.type {
        case .lstat:
            var attrs = SFTPFileAttributes()
            attrs.flags = [.size, .permissions]
            attrs.size = resume ? 1 : 0
            attrs.permissions = 0o100644
            return .attrs(id: id, attributes: attrs)
        case .open:
            if resume && !openedPrefix {
                openedPrefix = true
                return .handle(id: id, handle: Data([1]))
            }
            return .status(id: id, code: .permissionDenied, message: "")
        case .read:
            return .data(id: id, data: Data([7]))
        case .remove:
            var reader = SFTPReader(packet.payload)
            _ = try reader.readUInt32()
            removedPaths.append(try reader.readString())
            return .status(id: id, code: .ok, message: "")
        default:
            return .status(id: id, code: .ok, message: "")
        }
    }
}

/// 上传提交阶段全部失败的传输对端：posix-rename 不支持、RENAME 被拒、目标已存在、
/// 备份改名成功、替换重试失败、备份恢复成功；记录 REMOVE 路径与 RENAME 序列。
private actor CommitFailPeer: SftpProcessTransport {
    private(set) var removedPaths: [String] = []
    private(set) var renameTargets: [String] = []
    private var lstatCount = 0
    private var renameCount = 0

    nonisolated func send(_ frame: Data) {}
    nonisolated func abandon(id: UInt32) {}
    nonisolated func close() {}
    func waitVersion() async throws {}

    private func paths(_ payload: Data) throws -> (String, String) {
        var reader = SFTPReader(payload)
        _ = try reader.readUInt32()
        return (try reader.readString(), try reader.readString())
    }

    func request(id: UInt32, frame: Data) async throws -> SFTPResponse {
        guard let (packet, _) = SFTPWire.decodeFrame(from: frame) else { throw SftpError.ioError("无法解析请求") }
        switch packet.type {
        case .lstat:
            lstatCount += 1
            if lstatCount == 1 { return .status(id: id, code: .noSuchFile, message: "") }
            var attrs = SFTPFileAttributes()
            attrs.flags = [.permissions]
            attrs.permissions = 0o100644
            return .attrs(id: id, attributes: attrs)
        case .open, .opendir:
            return .handle(id: id, handle: Data([1]))
        case .write, .close:
            return .status(id: id, code: .ok, message: "")
        case .extended:
            return .status(id: id, code: .opUnsupported, message: "")
        case .rename:
            renameCount += 1
            let (_, to) = try paths(packet.payload)
            renameTargets.append(to)
            // 1: part→目标 被拒；2: 目标→备份 成功；3: part→目标 重试失败；4: 备份→目标 恢复成功。
            if renameCount == 1 || renameCount == 3 {
                return .status(id: id, code: .failure, message: "")
            }
            return .status(id: id, code: .ok, message: "")
        case .remove:
            var reader = SFTPReader(packet.payload)
            _ = try reader.readUInt32()
            removedPaths.append(try reader.readString())
            return .status(id: id, code: .ok, message: "")
        default:
            return .status(id: id, code: .ok, message: "")
        }
    }
}

final class SFTPReliabilityRegressionTests: XCTestCase {
    private func tempFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return url
    }

    /// 服务端返回普通文件属性但省略 size 标志时，长度未知不应被当成 0 而误报“下载长度不符”。
    func testDownloadTreatsMissingSizeFlagAsUnknownLength() async throws {
        var attrs = SFTPFileAttributes()
        attrs.flags = [.permissions]
        attrs.permissions = 0o100644
        let payload = Data((0..<5).map { UInt8($0) })
        let peer = AttrsPeer(attributes: attrs, bytes: payload)
        let client = RemoteSftpClient(config: SftpConfig(host: "alpha", user: "one"), connectedTransport: peer)
        let target = try tempFile(Data())
        defer { try? FileManager.default.removeItem(at: target) }
        try await client.download(remote: "file", local: target, progress: nil)
        XCTAssertEqual(try Data(contentsOf: target), payload)
    }

    /// LocalSftpClient 的 root 参数必须作为空路径列目录的默认目录，而不是被静默忽略。
    func testLocalSftpClientUsesConfiguredRootForEmptyPath() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-root-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = "marker-" + UUID().uuidString
        try Data([1]).write(to: root.appendingPathComponent(marker))
        let client = LocalSftpClient(root: root.path)
        try await client.connect()
        let listed = try await client.listDirectory("")
        XCTAssertTrue(listed.contains { $0.name == marker })
        client.disconnect()
    }

    func testUploadOpenFailurePreservesPreexistingFile() async throws {
        let source = try tempFile(Data([7, 8]))
        defer { try? FileManager.default.removeItem(at: source) }

        let cleanupPeer = OpenFailPeer()
        let cleanupClient = RemoteSftpClient(config: SftpConfig(host: "alpha", user: "one"),
                                             connectedTransport: cleanupPeer)
        do {
            try await cleanupClient.upload(local: source, remote: "dir/target", progress: nil)
            XCTFail("OPEN 被拒后不应上传成功")
        } catch SftpError.protocolError { }
        let removed = await cleanupPeer.removedPaths
        XCTAssertTrue(removed.isEmpty)

        let keepPeer = OpenFailPeer(resume: true)
        let keepClient = RemoteSftpClient(config: SftpConfig(host: "alpha", user: "one"),
                                          connectedTransport: keepPeer)
        keepClient.partialPolicy = .keepForResume
        do {
            try await keepClient.upload(local: source, remote: "dir/target", progress: nil)
            XCTFail("OPEN 被拒后不应上传成功")
        } catch SftpError.protocolError { }
        let keptRemoved = await keepPeer.removedPaths
        XCTAssertTrue(keptRemoved.isEmpty)
    }

    /// 提交失败且已恢复原文件时，提示不得承诺“临时文件保留供重试”——默认 cleanup 策略会删除它。
    func testCommitFailureMessageMatchesPartialPolicyCleanup() async throws {
        let source = try tempFile(Data([1, 2, 3, 4]))
        defer { try? FileManager.default.removeItem(at: source) }
        let peer = CommitFailPeer()
        let client = RemoteSftpClient(config: SftpConfig(host: "alpha", user: "one"), connectedTransport: peer)
        do {
            try await client.upload(local: source, remote: "dir/target", progress: nil)
            XCTFail("提交失败后不应上传成功")
        } catch SftpError.protocolError(let message) {
            XCTAssertTrue(message.contains("已恢复原文件"), "应说明原文件已恢复: \(message)")
            XCTAssertFalse(message.contains("保留供重试"), "默认清理策略下不得承诺保留临时文件: \(message)")
        }
        let removed = await peer.removedPaths
        XCTAssertEqual(removed, ["dir/target.macxterm-part"])
        let targets = await peer.renameTargets
        // part→目标、目标→备份、part→目标（重试）、备份→目标（恢复）。
        XCTAssertEqual(targets.count, 4)
        XCTAssertEqual(targets.last, "dir/target")
    }
}
