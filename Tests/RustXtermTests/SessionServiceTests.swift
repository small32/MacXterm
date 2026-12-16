import XCTest
@testable import RustXterm

final class SessionServiceTests: XCTestCase {
    let ssh27 = "#109#0%10.0.0.1%22%root%%-1%-1%%%%%0%0%0%%%-1%0%0%0%%1080%%0%0%1%#MobaFont%10%0%0%0%15%236,236,236%30,30,30%180,180,192%0%-1%0%%xterm%-1%0%_Std_Colors_0_%80%24%0%1%-1%<none>%%0%0%-1%-1#0# #-1"

    /// 端到端闭环：INI -> store -> 导出 INI -> 书签串逐字节一致。
    func testImportExportRoundtrip() throws {
        let iniText = "[Bookmarks]\r\nSubRep=\r\nImgNum=1\r\nDemo=\(ssh27)\r\n[Misc]\r\nX=1\r\n"
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("rx-ini-\(UUID().uuidString).ini")
        try iniText.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }

        var service = SessionService()
        let imported = try service.importINI(path: tmp)
        XCTAssertEqual(imported, 1)
        XCTAssertEqual(service.store.list().count, 1)

        let exported = try service.exportINI()
        XCTAssertEqual(exported.count, 1)
        let out = String(data: exported.data, encoding: .utf8)!
        XCTAssertTrue(out.contains("Demo=\(ssh27)"), "导出串必须与原始逐字节一致")
        XCTAssertTrue(out.contains("[Misc]"))
    }

    func testExportWithTemplateKeepsOtherSections() throws {
        let tplText = "[Misc]\r\nVersion=1\r\n[Bookmarks]\r\nSubRep=\r\nImgNum=9\r\nOLD=x\r\n[Other]\r\nX=1\r\n"
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("rx-tpl-\(UUID().uuidString).ini")
        try tplText.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }

        var service = SessionService()
        let s = Session(name: "Demo", kind: .ssh, host: "10.0.0.1", port: 22)
        var withRaw = s
        withRaw.options["moba.bookmark"] = ssh27
        service.store.add(withRaw)

        let exported = try service.exportINI(template: tmp)
        let out = String(data: exported.data, encoding: .utf8)!
        XCTAssertTrue(out.contains("Demo=\(ssh27)"))
        XCTAssertFalse(out.contains("OLD=x"))
        XCTAssertTrue(out.contains("Version=1"))
        XCTAssertTrue(out.contains("[Other]"))
    }

    func testTreeDedupsGroups() {
        var service = SessionService()
        for name in ["A", "B"] {
            let p = SessionPath.parse("User sessions\\Group\\\(name)")
            service.store.add(Session(path: p, name: name, kind: .ssh,
                                      conn: ConnectionParams(host: "10.0.0.1", port: 22)))
        }
        let tree = service.tree()
        XCTAssertEqual(tree.count, 4)
        XCTAssertEqual(tree[0].label, "User sessions")
        XCTAssertEqual(tree[0].kind, "group")
        XCTAssertEqual(tree[1].label, "Group")
        XCTAssertEqual(tree[1].kind, "folder")
    }

    func testBookmarkKeyStripsPrefix() {
        let service = SessionService()
        let p = SessionPath.parse("Bookmarks\\A (root)")
        let s = Session(path: p, name: "A (root)", kind: .ssh)
        XCTAssertEqual(service.bookmarkKey(s), "A (root)")
    }
}
