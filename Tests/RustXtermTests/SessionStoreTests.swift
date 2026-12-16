import XCTest
@testable import RustXterm

final class SessionStoreTests: XCTestCase {
    func testAddAndList() {
        var store = SessionStore()
        let s = Session(name: "demo", kind: .ssh, host: "127.0.0.1", port: 22)
        XCTAssertFalse(store.add(s))
        XCTAssertEqual(store.list().count, 1)
        XCTAssertTrue(store.add(s), "重复添加应返回 existed")
    }

    func testTSVRoundtrip() throws {
        var store = SessionStore()
        var s = Session(name: "demo", kind: .ssh, host: "10.0.0.1", port: 22)
        s.conn.user = "root"
        s.group = "实验室"
        // 逗号和等号是 options 分隔符，必须能往返
        s.options["moba.bookmark"] = "#109#0%10.0.0.1%22%root%236,236,236%a=b"
        s.options["a=b"] = "c,d=e"
        store.add(s)

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("rx-store-\(UUID().uuidString).tsv")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try store.save(to: tmp)

        let result = try XCTUnwrap(try? SessionStore.load(from: tmp).get())
        let loaded = result.0
        XCTAssertTrue(result.1.isEmpty)
        XCTAssertEqual(loaded.list().count, 1)
        XCTAssertEqual(loaded.list()[0].options["moba.bookmark"], s.options["moba.bookmark"])
        XCTAssertEqual(loaded.list()[0].options["a=b"], "c,d=e")
    }

    func testMalformedLinesSkipped() throws {
        let text = """
        # comment
        settings\tbash\tdark\t0
        short\tline
        x\ty\tssh\th\t22\tu\tg
        x2\ty2\tsshx\th\t22\tu\tg
        x3\ty3\tssh\th\t99999\tu\tg
        """
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("rx-bad-\(UUID().uuidString).tsv")
        try text.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let result = try XCTUnwrap(try? SessionStore.load(from: tmp).get())
        XCTAssertEqual(result.0.list().count, 1)
        XCTAssertEqual(result.1.count, 3, "三条坏数据应产生三个警告")
    }
}
