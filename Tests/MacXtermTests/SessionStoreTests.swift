import XCTest
@testable import MacXterm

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

    // MARK: - 最近使用 / 排序 / 分组

    private func makeStore() -> SessionStore {
        var store = SessionStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var a = Session(name: "zeta", kind: .ssh, host: "10.0.0.1", port: 22)
        a.group = "研发"
        a.sortOrder = 2
        a.lastUsed = base.addingTimeInterval(10)
        var b = Session(name: "alpha", kind: .ssh, host: "10.0.0.2", port: 22)
        b.group = "研发"
        b.sortOrder = 1
        var c = Session(name: "beta", kind: .ssh, host: "10.0.0.3", port: 22)
        c.group = "运维"
        c.lastUsed = base.addingTimeInterval(30)
        var d = Session(name: "gamma", kind: .ssh, host: "10.0.0.4", port: 22) // 未分组、未使用
        d.sortOrder = 0
        var e = Session(name: "delta", kind: .ssh, host: "10.0.0.5", port: 22)
        e.group = "运维"
        e.lastUsed = base.addingTimeInterval(20)
        for x in [a, b, c, d, e] { store.add(x) }
        return store
    }

    func testLastUsedAndSortOrderRoundtrip() throws {
        let store = makeStore()
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-p4-store-\(UUID().uuidString).tsv")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try store.save(to: tmp)
        let (loaded, warnings) = try SessionStore.load(from: tmp).get()
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertEqual(loaded.list().count, store.list().count)
        let original = Dictionary(uniqueKeysWithValues: store.list().map { ($0.path.key, $0) })
        for s in loaded.list() {
            let o = original[s.path.key]
            XCTAssertEqual(s.lastUsed, o?.lastUsed)
            XCTAssertEqual(s.sortOrder, o?.sortOrder)
            XCTAssertEqual(s.group, o?.group)
        }
    }

    func testOldFileWithoutNewColumnsLoads() throws {
        // 旧格式只有 8 列：lastUsed=nil, sortOrder=0
        var oldStore = SessionStore()
        oldStore.add(Session(name: "legacy", kind: .ssh, host: "10.0.0.9", port: 22))
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("mx-p4-old-\(UUID().uuidString).tsv")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let oldText = "# MacXterm sessions\nsettings\tbash\tdark\t0\nlegacy\tlegacy\tssh\t10.0.0.9\t22\t-\t-\tf0=0\n"
        try oldText.write(to: tmp, atomically: true, encoding: .utf8)
        let (loaded, warnings) = try SessionStore.load(from: tmp).get()
        XCTAssertTrue(warnings.isEmpty)
        let s = loaded.list().first
        XCTAssertEqual(s?.name, "legacy")
        XCTAssertNil(s?.lastUsed)
        XCTAssertEqual(s?.sortOrder, 0)
    }

    func testTouchAndRecent() {
        var store = makeStore()
        XCTAssertFalse(store.touch("nonexistent"))
        // 默认顺序：未使用被排除，按 lastUsed 降序
        let recent = store.recent()
        XCTAssertEqual(recent.map { $0.name }, ["beta", "delta", "zeta"])
        XCTAssertEqual(store.recent(limit: 2).map { $0.name }, ["beta", "delta"])
        XCTAssertEqual(store.recent(limit: 0), [])
        // touch 更新时间并置顶（可通过名称或完整路径查找）
        XCTAssertTrue(store.touch("alpha", at: Date(timeIntervalSince1970: 1_800_000_000)))
        XCTAssertEqual(store.recent().map { $0.name }, ["alpha", "beta", "delta", "zeta"])
        XCTAssertTrue(store.touch("gamma", at: Date(timeIntervalSince1970: 1_700_000_100)))
        XCTAssertEqual(store.recent().map { $0.name }, ["alpha", "gamma", "beta", "delta", "zeta"])
    }

    func testSortOrders() {
        let store = makeStore()
        XCTAssertEqual(store.sortedSessions(by: .name).map { $0.name }, ["alpha", "beta", "delta", "gamma", "zeta"])
        XCTAssertEqual(store.sortedSessions(by: .lastUsed).map { $0.name }, ["beta", "delta", "zeta", "alpha", "gamma"])
        XCTAssertEqual(store.sortedSessions(by: .custom).map { $0.name }, ["beta", "delta", "gamma", "alpha", "zeta"])
        // group：分组升序（UTF-8 字典序），组内 sortOrder 升序；未分组最后
        let grouped = store.sortedSessions(by: .group)
        XCTAssertEqual(grouped.map { $0.name }, ["alpha", "zeta", "beta", "delta", "gamma"])
        // path 默认不变
        XCTAssertEqual(store.sortedSessions(by: .path).map { $0.name }, ["alpha", "beta", "delta", "gamma", "zeta"])
    }

    func testGrouping() {
        let store = makeStore()
        let groups = store.grouped()
        // 命名分组按名称升序，未分组在最后
        XCTAssertEqual(groups.map { $0.name }, ["研发", "运维", nil])
        XCTAssertEqual(groups[0].sessions.map { $0.name }, ["alpha", "zeta"]) // 组内按 sortOrder
        XCTAssertEqual(groups[1].sessions.map { $0.name }, ["beta", "delta"])
        XCTAssertEqual(groups[2].displayName, "未分组")
        XCTAssertEqual(store.sessions(inGroup: "运维").map { $0.name }, ["beta", "delta"])
        XCTAssertEqual(store.sessions(inGroup: nil).map { $0.name }, ["gamma"])
    }

    func testServiceTouchAndRecent() {
        var service = SessionService(store: makeStore())
        XCTAssertTrue(service.touch("gamma", at: Date(timeIntervalSince1970: 1_900_000_000)))
        XCTAssertEqual(service.recent(limit: 1).map { $0.name }, ["gamma"])
        XCTAssertEqual(service.groupedSessions().count, 3)
        XCTAssertEqual(service.sortedSessions(by: .name).first?.name, "alpha")
    }
}
