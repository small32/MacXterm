import XCTest
@testable import RustXterm

final class BookmarkCodecTests: XCTestCase {
    /// 实测 27 字段 SSH 布局（脱敏样例）。
    let ssh27 = "#109#0%10.0.0.1%22%root%%-1%-1%%%%%0%0%0%%%-1%0%0%0%%1080%%0%0%1%#MobaFont%10%0%0%0%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%-1#0# #-1"

    func testDecodeEncodeRoundtrip() throws {
        let rec = try XCTUnwrap(try BookmarkRecord.decode(ssh27).get())
        XCTAssertEqual(rec.typeCode, 109)
        XCTAssertEqual(rec.kind, .ssh)
        XCTAssertEqual(rec.host, "10.0.0.1")
        XCTAssertEqual(rec.port, 22)
        XCTAssertEqual(rec.user, "root")
        XCTAssertEqual(rec.encode(), ssh27, "必须逐字节往返")
    }

    func testRetargetKeepsLayoutAndTail() throws {
        var rec = try XCTUnwrap(try BookmarkRecord.decode(ssh27).get())
        let originalFieldCount = rec.fields.count
        let originalTail = rec.tailGroups
        rec.retarget(host: "9.9.9.9", port: 2200, user: "alice")
        XCTAssertEqual(rec.host, "9.9.9.9")
        XCTAssertEqual(rec.port, 2200)
        XCTAssertEqual(rec.user, "alice")
        XCTAssertEqual(rec.fields.count, originalFieldCount)
        XCTAssertEqual(rec.tailGroups, originalTail)
    }

    func testAllTemplatesRoundtrip() throws {
        for code in [109, 91, 128, 105] {
            let skel = try XCTUnwrap(BookmarkTemplate.skeleton(for: code))
            let rec = try XCTUnwrap(try BookmarkRecord.decode(skel).get())
            XCTAssertEqual(rec.encode(), skel, "类型码 \(code) 往返失败")
        }
    }

    func testFromConnectionUsesTemplate() throws {
        let rec = try XCTUnwrap(BookmarkTemplate.record(for: .ssh, host: "1.2.3.4", port: 2222, user: "bob"))
        XCTAssertEqual(rec.host, "1.2.3.4")
        XCTAssertEqual(rec.port, 2222)
        XCTAssertEqual(rec.user, "bob")
        XCTAssertEqual(rec.fields.count, 27)
    }

    func testUnknownTypeHasNoTemplate() {
        XCTAssertNil(BookmarkTemplate.skeleton(for: 999))
    }

    func testSessionsListRoundtrip() {
        let s = "ssh:root@10.0.0.1|ssh:user@10.0.0.2|"
        let list = SessionsList.decode(s)
        XCTAssertEqual(list.entries.count, 2)
        XCTAssertEqual(list.encode(), s)
    }

    func testSessionPathParse() {
        let p = SessionPath.parse("User sessions/Project/Session")
        XCTAssertEqual(p.segments, ["User sessions", "Project", "Session"])
        XCTAssertEqual(p.key, "User sessions\\Project\\Session")
        XCTAssertEqual(p.name, "Session")
    }
}
