import XCTest
@testable import MacXterm

final class SFTPProtocolTests: XCTestCase {
    // MARK: - 长度前缀与基础类型

    func testEncodeFrameLengthPrefix() {
        let frame = SFTPWire.encodeInit(version: 3)
        // length = 1(type) + 4(version) = 5
        XCTAssertEqual(Array(frame.prefix(4)), [0, 0, 0, 5])
        XCTAssertEqual(frame[4], SFTPPacketType.`init`.rawValue)
        XCTAssertEqual(Array(frame[5...]), [0, 0, 0, 3])
    }

    func testEncodeOpen() {
        let frame = SFTPWire.encodeOpen(id: 7, path: "/tmp/a b.txt", flags: [.write, .creat, .trunc])
        guard let (decoded, consumed) = SFTPWire.decodeFrame(from: frame) else {
            return XCTFail("无法解析编码后的帧")
        }
        XCTAssertEqual(consumed, frame.count)
        XCTAssertEqual(decoded.type, .open)
        var r = SFTPReader(decoded.payload)
        XCTAssertEqual(try? r.readUInt32(), 7)
        XCTAssertEqual(try? r.readString(), "/tmp/a b.txt")
        let flags = SFTPOpenFlags(rawValue: (try? r.readUInt32()) ?? 0)
        XCTAssertTrue(flags.contains(.write))
        XCTAssertTrue(flags.contains(.creat))
        XCTAssertTrue(flags.contains(.trunc))
        XCTAssertFalse(flags.contains(.read))
        // 空属性 flags = 0
        XCTAssertEqual(try? r.readUInt32(), 0)
        XCTAssertTrue(r.isAtEnd)
    }

    func testEncodeReadAndWriteOffsets() {
        let handle = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let read = SFTPWire.encodeRead(id: 42, handle: handle, offset: 4_294_967_296, length: 32768)
        guard let (rf, _) = SFTPWire.decodeFrame(from: read) else { return XCTFail("读帧解析失败") }
        XCTAssertEqual(rf.type, .read)
        var rr = SFTPReader(rf.payload)
        XCTAssertEqual(try? rr.readUInt32(), 42)
        XCTAssertEqual(try? rr.readStringBytes(), handle)
        XCTAssertEqual(try? rr.readUInt64(), 4_294_967_296)
        XCTAssertEqual(try? rr.readUInt32(), 32768)

        let payload = Data("hello".utf8)
        let write = SFTPWire.encodeWrite(id: 43, handle: handle, offset: 1_000, data: payload)
        guard let (wf, _) = SFTPWire.decodeFrame(from: write) else { return XCTFail("写帧解析失败") }
        XCTAssertEqual(wf.type, .write)
        var wr = SFTPReader(wf.payload)
        XCTAssertEqual(try? wr.readUInt32(), 43)
        XCTAssertEqual(try? wr.readStringBytes(), handle)
        XCTAssertEqual(try? wr.readUInt64(), 1_000)
        XCTAssertEqual(try? wr.readStringBytes(), payload)
    }

    func testDecodeFramePartialReturnsNil() {
        let frame = SFTPWire.encodeInit()
        XCTAssertNil(SFTPWire.decodeFrame(from: frame.prefix(3)))
        XCTAssertNil(SFTPWire.decodeFrame(from: frame.prefix(frame.count - 1)))
        let ok = SFTPWire.decodeFrame(from: frame)
        XCTAssertEqual(ok?.consumed, frame.count)
    }

    // MARK: - 响应解析

    func testDecodeStatus() {
        let payload = SFTPWire.uint32(9) + SFTPWire.uint32(2) + SFTPWire.string("No such file") + SFTPWire.string("en")
        let frame = SFTPWire.Frame(type: .status, payload: payload)
        XCTAssertEqual(try SFTPResponse.decode(frame), .status(id: 9, code: .noSuchFile, message: "No such file"))
    }

    func testDecodeHandleAndData() {
        let handleFrame = SFTPWire.Frame(type: .handle, payload: SFTPWire.uint32(1) + SFTPWire.bytes(Data([1, 2, 3])))
        XCTAssertEqual(try SFTPResponse.decode(handleFrame), .handle(id: 1, handle: Data([1, 2, 3])))
        let dataFrame = SFTPWire.Frame(type: .data, payload: SFTPWire.uint32(2) + SFTPWire.bytes(Data("abc".utf8)))
        XCTAssertEqual(try SFTPResponse.decode(dataFrame), .data(id: 2, data: Data("abc".utf8)))
    }

    func testDecodeNameWithAttributes() throws {
        // 一个目录 + 一个 1234 字节文件
        var dirAttrs = SFTPFileAttributes()
        dirAttrs.flags = [.permissions, .acmodtime]
        dirAttrs.permissions = 0o040755 // S_IFDIR | 755
        dirAttrs.mtime = 1_700_000_000
        var fileAttrs = SFTPFileAttributes()
        fileAttrs.flags = [.size, .permissions, .acmodtime]
        fileAttrs.size = 1234
        fileAttrs.permissions = 0o100644 // S_IFREG | 644
        fileAttrs.mtime = 1_700_000_100

        func attrs(_ a: SFTPFileAttributes) -> Data {
            var out = SFTPWire.uint32(a.flags.rawValue)
            if a.flags.contains(.size) { out += SFTPWire.uint64(a.size) }
            if a.flags.contains(.permissions) { out += SFTPWire.uint32(a.permissions) }
            if a.flags.contains(.acmodtime) { out += SFTPWire.uint32(a.atime); out += SFTPWire.uint32(a.mtime) }
            return out
        }
        let payload = SFTPWire.uint32(5) + SFTPWire.uint32(2)
            + SFTPWire.string("sub") + SFTPWire.string("drwxr-xr-x") + attrs(dirAttrs)
            + SFTPWire.string("a.txt") + SFTPWire.string("-rw-r--r-- 1234") + attrs(fileAttrs)
        let response = try SFTPResponse.decode(SFTPWire.Frame(type: .name, payload: payload))
        guard case .name(let id, let entries) = response else { return XCTFail("应为 name 响应") }
        XCTAssertEqual(id, 5)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].filename, "sub")
        XCTAssertTrue(entries[0].attributes.isDirectory)
        XCTAssertFalse(entries[0].attributes.isRegularFile)
        XCTAssertEqual(entries[1].filename, "a.txt")
        XCTAssertFalse(entries[1].attributes.isDirectory)
        XCTAssertTrue(entries[1].attributes.isRegularFile)
        XCTAssertEqual(entries[1].attributes.size, 1234)
        XCTAssertEqual(entries[1].attributes.modified?.timeIntervalSince1970, 1_700_000_100)
    }

    func testDecodeVersionWithExtensions() throws {
        let payload = SFTPWire.uint32(3) + SFTPWire.string("posix-rename@openssh.com") + SFTPWire.string("1")
        let response = try SFTPResponse.decode(SFTPWire.Frame(type: .version, payload: payload))
        guard case .version(let v, let ext) = response else { return XCTFail("应为 version 响应") }
        XCTAssertEqual(v, 3)
        XCTAssertEqual(ext.count, 1)
        XCTAssertEqual(ext[0].0, "posix-rename@openssh.com")
    }

    func testDecodeTruncatedThrows() {
        let frame = SFTPWire.Frame(type: .handle, payload: SFTPWire.uint32(1) + SFTPWire.uint32(10) + Data([1]))
        XCTAssertThrowsError(try SFTPResponse.decode(frame)) { error in
            XCTAssertEqual(error as? SFTPDecodeError, .truncated)
        }
    }

    func testDecodeUnknownTypeThrows() {
        let frame = SFTPWire.Frame(type: .open, payload: Data())
        XCTAssertThrowsError(try SFTPResponse.decode(frame)) { error in
            XCTAssertEqual(error as? SFTPDecodeError, .unexpectedType(SFTPPacketType.open.rawValue))
        }
    }

    func testStatusDescriptions() {
        XCTAssertEqual(SFTPStatus.ok.desc, "OK")
        XCTAssertEqual(SFTPStatus.eof.desc, "EOF")
        XCTAssertNotNil(SFTPStatus.noSuchFile.desc)
    }
}

final class LocalSftpClientTests: XCTestCase {
    func testLocalCRUDAndProgress() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-localsftp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let client = LocalSftpClient(root: root.path)
        try await client.connect()
        XCTAssertTrue(client.isConnected)

        try await client.createDirectory(root.appendingPathComponent("dir").path)
        let src = root.appendingPathComponent("src.bin")
        let payload = Data((0..<5000).map { UInt8(truncatingIfNeeded: $0) })
        try payload.write(to: src)
        var uploadProgress: (Int64, Int64) = (0, 0)
        try await client.upload(local: src, remote: root.appendingPathComponent("up.bin").path) { d, t in
            uploadProgress = (d, t)
        }
        XCTAssertEqual(uploadProgress.0, 5000)
        let listed = try await client.listDirectory(root.path)
        XCTAssertTrue(listed.contains { $0.name == "up.bin" && !$0.isDirectory && $0.size == 5000 })
        XCTAssertTrue(listed.contains { $0.name == "dir" && $0.isDirectory })

        var downloadProgress: (Int64, Int64) = (0, 0)
        let downloaded = root.appendingPathComponent("down.bin")
        try await client.download(remote: root.appendingPathComponent("up.bin").path, local: downloaded) { d, t in
            downloadProgress = (d, t)
        }
        XCTAssertEqual(downloadProgress.0, 5000)
        XCTAssertEqual(try Data(contentsOf: downloaded), payload)

        try await client.rename(from: root.appendingPathComponent("up.bin").path,
                                to: root.appendingPathComponent("moved.bin").path)
        let afterRename = try await client.listDirectory(root.path)
        XCTAssertTrue(afterRename.contains { $0.name == "moved.bin" })
        try await client.remove(root.appendingPathComponent("moved.bin").path)
        let afterRemove = try await client.listDirectory(root.path)
        XCTAssertFalse(afterRemove.contains { $0.name == "moved.bin" })
        client.disconnect()
        XCTAssertFalse(client.isConnected)
    }

    func testRemoteSftpClientNotConnectedBeforeConnect() async {
        let cfg = SftpConfig(host: "10.0.0.1", user: "user")
        let client = RemoteSftpClient(config: cfg)
        XCTAssertFalse(client.isConnected)
        do {
            _ = try await client.listDirectory("/")
            XCTFail("未连接应抛 notConnected")
        } catch { /* expected */ }
    }
}


final class SftpResumePrefixTests: XCTestCase {
    func testPartialPrefixMatchesExactPrefixAndRejectsMismatch() throws {
        let source = Data("0123456789abcdef".utf8)
        XCTAssertTrue(SftpPartialPrefix.matches(localData: source, remotePrefix: Data("012345".utf8)))
        XCTAssertFalse(SftpPartialPrefix.matches(localData: source, remotePrefix: Data("01234X".utf8)))
        XCTAssertFalse(SftpPartialPrefix.matches(localData: source, remotePrefix: Data("0123456789abcdef0".utf8)))
        XCTAssertTrue(SftpPartialPrefix.matches(localData: source, remotePrefix: Data("6789".utf8), offset: 6))
        XCTAssertEqual(SftpResumeVerification.prefixVerified.message, "已核对续传前缀内容（未校验整文件）")
        XCTAssertTrue(SftpResumeVerification.prefixMismatchRestarted.message.contains("从头传输"))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-prefix-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("part")
        try source.write(to: file)
        XCTAssertTrue(SftpPartialPrefix.matches(localURL: file, remotePrefix: Data("012345".utf8)))
        XCTAssertFalse(SftpPartialPrefix.matches(localURL: file, remotePrefix: Data("XXXXXX".utf8)))
    }
}


final class SftpPinnedHostKeyDisplayTests: XCTestCase {
    func testPinnedPolicyWithoutInteractiveCallbackAcceptsOnlyMatchingFingerprints() {
        let client = RemoteSftpClient(config: SftpConfig(host: "10.0.0.1", user: "user"))
        client.hostKeyConfirmation = nil
        client.hostKeyPolicy = .pinned(fingerprints: ["SHA256:MATCH"])
        let display = "10.0.0.1 ssh-ed25519 SHA256:MATCH\n10.0.0.1:2222 ssh-ed25519 SHA256:MATCH"
        XCTAssertTrue(client.confirmSystemHostKeyDisplay(display))
        XCTAssertFalse(client.confirmSystemHostKeyDisplay("10.0.0.1 ssh-ed25519 SHA256:OTHER"))
        client.hostKeyPolicy = .acceptAny
        XCTAssertTrue(client.confirmSystemHostKeyDisplay("10.0.0.1 ssh-ed25519 SHA256:OTHER"))
        client.hostKeyPolicy = .custom { _ in true }
        XCTAssertFalse(client.confirmSystemHostKeyDisplay(display))
    }
}
