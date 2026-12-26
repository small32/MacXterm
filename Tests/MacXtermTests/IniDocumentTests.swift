import XCTest
@testable import MacXterm

final class IniDocumentTests: XCTestCase {
    func testParseEncodeRoundtrip() {
        let text = "[Bookmarks]\r\nSubRep=\r\nImgNum=1\r\nDemo=#109#0%10.0.0.1%22%root%\r\n[Misc]\r\nLastSession=x\r\n"
        let doc = IniDocument.parse(data: text.data(using: .utf8)!)
        XCTAssertTrue(doc.crlf)
        XCTAssertEqual(String(data: Data(doc.encode()), encoding: .utf8), text)
    }

    func testBOMPreserved() {
        let text = "[Bookmarks]\r\nA=1\r\n"
        let withBOM = "\u{FEFF}" + text
        let doc = IniDocument.parse(data: withBOM.data(using: .utf8)!)
        XCTAssertTrue(doc.hasBOM)
        // String(data:encoding:.utf8) 会吞掉 BOM，用 String(decoding:as:) 校验字节保真。
        XCTAssertEqual(String(decoding: doc.encode(), as: UTF8.self), withBOM)
    }

    func testEntriesInSection() {
        let text = "[Other]\r\nX=1\r\n[Bookmarks]\r\nA=2\r\nSubRep=\r\nB=3\r\n"
        let doc = IniDocument.parse(data: text.data(using: .utf8)!)
        let entries = doc.entries(in: "Bookmarks")
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].key, "A")
        XCTAssertEqual(entries[1].key, "SubRep")
    }

    func testReplaceBookmarksKeepsOtherSections() {
        let text = "[Bookmarks]\r\nSubRep=\r\nImgNum=1\r\nOLD=#109#0%old%22%u%\r\n[Other]\r\nX=1\r\n"
        var doc = IniDocument.parse(data: text.data(using: .utf8)!)
        doc.replace(section: "Bookmarks", with: [(key: "NEW", value: "#109#0%new%22%u%")])
        let out = String(data: Data(doc.encode()), encoding: .utf8)!
        XCTAssertFalse(out.contains("OLD="))
        XCTAssertTrue(out.contains("NEW="))
        XCTAssertTrue(out.contains("SubRep="))
        XCTAssertTrue(out.contains("[Other]"))
        XCTAssertTrue(out.contains("X=1"))
    }
}
