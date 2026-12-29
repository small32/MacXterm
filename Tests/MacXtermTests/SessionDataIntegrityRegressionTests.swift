import Foundation
import XCTest
@testable import MacXterm

final class SessionDataIntegrityRegressionTests: XCTestCase {
    func testAmbiguousNamesRequirePathAndDuplicateExportKeysAreRejected() throws {
        var store = SessionStore()
        for folder in ["Bookmarks", "Ops"] {
            var session = Session(name: "A", kind: .ssh, host: "example.test", port: 22)
            session.path = SessionPath([folder, "A"])
            store.add(session)
        }
        XCTAssertNil(store.find(ident: "A"))
        XCTAssertEqual(store.find(ident: "Ops\\A"), "Ops\\A")
        XCTAssertEqual(try SessionService(store: store).exportINI().count, 2)
        store.add(Session(name: "A", kind: .ssh, host: "local.test", port: 22))
        XCTAssertEqual(store.find(ident: "A"), "A")
        XCTAssertThrowsError(try SessionService(store: store).exportINI())
    }

    func testCRLFFileAndEmbeddedLineBreaksRoundTrip() throws {
        try withTempStore { url in
            var store = SessionStore()
            var s = Session(name: "work", kind: .ssh, host: "example.test", port: 22)
            s.options["note"] = "first\r\nsecond"
            store.add(s)
            try store.save(to: url)
            let crlf = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\n", with: "\r\n")
            try Data(crlf.utf8).write(to: url)
            XCTAssertEqual(try SessionStore.load(from: url).get().0, store)
        }
    }

    // MARK: - IniDocument 字节保真

    /// 非法尾字节（GBK 首字节 0x81 + 0x30，GB18030 四字节序列前缀）：
    /// 旧实现映射为 U+FFFD，编码时退化成 "?" 并丢失首字节 0x81。
    func testInvalidGBKTrailBytePreservedByteForByte() {
        var bytes: [UInt8] = [0x5B, 0x53, 0x5D] // [S]
        bytes += [0x0D, 0x0A]
        bytes += Array("K=".utf8)
        bytes += [0x81, 0x30]
        bytes += [0x0D, 0x0A]
        let doc = IniDocument.parse(bytes)
        XCTAssertEqual(doc.encode(), bytes, "非法 GBK 序列必须逐字节往返")
        XCTAssertEqual(doc.entries(in: "S").count, 1)
    }

    func testGB18030FourByteSequenceRoundtrips() {
        var bytes: [UInt8] = Array("V=".utf8)
        bytes += [0x81, 0x30, 0x81, 0x30, 0x0D, 0x0A]
        let doc = IniDocument.parse(bytes)
        XCTAssertEqual(doc.encode(), bytes)
    }

    func testValidMultibyteSequencesStillRoundtrip() {
        // GBK「中」= D6 D0；UTF-8「中」= E4 B8 AD；0x80 首字节与 0x7F 非法尾字节也须保留。
        var bytes: [UInt8] = Array("G=".utf8)
        bytes += [0xD6, 0xD0]
        bytes += [0x0D, 0x0A, 0x55, 0x3D] // "U="
        bytes += [0xE4, 0xB8, 0xAD]
        bytes += [0x0D, 0x0A, 0x4C, 0x3D] // "L="
        bytes += [0x80, 0x81, 0x7F, 0x41]
        bytes += [0x0D, 0x0A]
        let doc = IniDocument.parse(bytes)
        XCTAssertEqual(doc.encode(), bytes)
    }

    // MARK: - SessionStore TSV 哨兵与转义

    private func withTempStore(_ body: (URL) throws -> Void) throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-regress-\(UUID().uuidString).tsv")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try body(tmp)
    }

    /// user/group 真实值 "-" 曾被 nil 哨兵吞掉；"\-"（反斜杠+连字符）也须原样保留。
    func testDashUserAndGroupSurviveTSVRoundtrip() throws {
        var store = SessionStore()
        var dash = Session(name: "dash", kind: .ssh, host: "10.0.0.1", port: 22)
        dash.conn.user = "-"
        dash.group = "-"
        store.add(dash)
        var bsDash = Session(name: "bsdash", kind: .ssh, host: "10.0.0.2", port: 22)
        bsDash.conn.user = "\\-"
        store.add(bsDash)
        store.add(Session(name: "nouser", kind: .ssh, host: "10.0.0.3", port: 22))

        try withTempStore { url in
            try store.save(to: url)
            let (loaded, warnings) = try SessionStore.load(from: url).get()
            XCTAssertTrue(warnings.isEmpty)
            XCTAssertEqual(loaded.sessions["dash"]?.conn.user, "-")
            XCTAssertEqual(loaded.sessions["dash"]?.group, "-")
            XCTAssertEqual(loaded.sessions["bsdash"]?.conn.user, "\\-")
            XCTAssertNil(loaded.sessions["nouser"]?.conn.user)
            XCTAssertNil(loaded.sessions["nouser"]?.group)
        }
    }

    /// 路径段以 \r 开头时，旧实现写原始 CR 会被加载端的换行修剪吞掉。
    func testCarriageReturnInPathAndNameSurvivesTSVRoundtrip() throws {
        var store = SessionStore()
        var s = Session(name: "a\rb", kind: .ssh, host: "10.0.0.4", port: 22)
        s.path = SessionPath(["\rwork", "sub"])
        store.add(s)

        try withTempStore { url in
            try store.save(to: url)
            let (loaded, warnings) = try SessionStore.load(from: url).get()
            XCTAssertTrue(warnings.isEmpty)
            let back = try XCTUnwrap(loaded.sessions["\rwork\\sub"])
            XCTAssertEqual(back.path.segments, ["\rwork", "sub"])
            XCTAssertEqual(back.name, "a\rb")
        }
    }

    /// 普通列中的裸 "-" 不转义，导出文本保持可读且往返不变。
    func testPlainDashInOtherColumnsStaysLiteral() throws {
        var store = SessionStore()
        store.add(Session(name: "demo-1", kind: .ssh, host: "my-host", port: 22))
        try withTempStore { url in
            try store.save(to: url)
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(text.contains("demo-1\tssh\tmy-host\t22"))
            let (loaded, warnings) = try SessionStore.load(from: url).get()
            XCTAssertTrue(warnings.isEmpty)
            XCTAssertEqual(loaded.list().first?.name, "demo-1")
            XCTAssertEqual(loaded.list().first?.conn.host, "my-host")
        }
    }

    /// 旧版本写出的 "-" 哨兵语义保持不变：仍解析为 nil。
    func testLegacyDashSentinelStillLoadsAsNil() throws {
        let text = "legacy\tlegacy\tssh\t10.0.0.9\t22\t-\t-\t\n"
        try withTempStore { url in
            try Data(text.utf8).write(to: url)
            let (loaded, warnings) = try SessionStore.load(from: url).get()
            XCTAssertTrue(warnings.isEmpty)
            let s = loaded.list().first
            XCTAssertEqual(s?.name, "legacy")
            XCTAssertNil(s?.conn.user)
            XCTAssertNil(s?.group)
        }
    }
}
