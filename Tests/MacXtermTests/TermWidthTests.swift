import XCTest
@testable import MacXterm

/// Unicode 16.0.0 终端列宽表驱动测试：Emoji_Presentation + East_Asian_Width。
final class TermWidthTests: XCTestCase {
    // MARK: - 辅助

    private func scalar(_ value: UInt32) -> UnicodeScalar {
        guard let scalar = UnicodeScalar(value) else {
            fatalError("U+\(String(value, radix: 16, uppercase: true)) is not a Unicode scalar")
        }
        return scalar
    }

    private func text(_ value: UInt32) -> String {
        String(scalar(value))
    }

    private func describe(_ text: String) -> String {
        text.unicodeScalars.map { "U+" + String($0.value, radix: 16, uppercase: true) }.joined(separator: " ")
    }

    private func assertWidth(_ text: String, _ expected: Int, _ note: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(text.count, 1, "\(note)：必须是单个字素簇 [\(describe(text))]", file: file, line: line)
        guard text.count == 1, let ch = text.first else { return }
        XCTAssertEqual(TermScreen.Cell.measureDisplayWidth(ch), expected,
                       "\(note) [\(describe(text))]", file: file, line: line)
    }

    private func assertAllWidth(_ expected: Int, _ cases: [(String, String)],
                                file: StaticString = #filePath, line: UInt = #line) {
        for (glyph, note) in cases {
            assertWidth(glyph, expected, note, file: file, line: line)
        }
    }

    private func unpack(_ packed: UInt64) -> (start: UInt32, end: UInt32) {
        (UInt32(truncatingIfNeeded: packed >> 32), UInt32(truncatingIfNeeded: packed))
    }

    private func codePointCount(_ ranges: [UInt64]) -> Int {
        ranges.reduce(0) { total, packed in
            let range = unpack(packed)
            return total + Int(range.end - range.start) + 1
        }
    }

    private var allTables: [(name: String, ranges: [UInt64])] {
        [
            ("Emoji_Presentation", TermWidthTable.emojiPresentationRanges),
            ("Emoji", TermWidthTable.emojiRanges),
            ("East_Asian_Width W/F", TermWidthTable.wideRanges),
        ]
    }

    // MARK: - 既有行为不回退

    func testExistingWidthExpectationsDoNotRegress() {
        assertWidth("✓", 1, "U+2713 CHECK MARK 默认文本呈现")
        assertWidth("❤", 1, "U+2764 RED HEART 默认文本呈现")
        assertWidth("✓\u{FE0F}", 2, "U+2713 + VS16")
        assertWidth("❤\u{FE0F}", 2, "U+2764 + VS16")
        assertWidth("✅", 2, "U+2705 WHITE HEAVY CHECK MARK")
        assertWidth("你", 2, "U+4F60 CJK 统一表意文字")
        assertWidth("🙂", 2, "U+1F642 SLIGHTLY SMILING FACE")
    }

    // MARK: - Emoji_Presentation

    func testEmojiPresentationCharactersAreTwoColumns() {
        let bmp: [(String, String)] = [
            ("⌚", "U+231A WATCH"),
            ("⌛", "U+231B HOURGLASS"),
            ("⏩", "U+23E9 FAST-FORWARD BUTTON"),
            ("⏪", "U+23EA FAST REVERSE BUTTON"),
            ("⏫", "U+23EB FAST UP BUTTON"),
            ("⏬", "U+23EC FAST DOWN BUTTON"),
            ("⏰", "U+23F0 ALARM CLOCK"),
            ("⏳", "U+23F3 HOURGLASS NOT DONE"),
            ("☕", "U+2615 HOT BEVERAGE"),
            ("♈", "U+2648 ARIES"),
            ("♿", "U+267F WHEELCHAIR SYMBOL"),
            ("⚓", "U+2693 ANCHOR"),
            ("⚡", "U+26A1 HIGH VOLTAGE"),
            ("⚽", "U+26BD SOCCER BALL"),
            ("⛄", "U+26C4 SNOWMAN WITHOUT SNOW"),
            ("⛔", "U+26D4 NO ENTRY"),
            ("⛪", "U+26EA CHURCH"),
            ("⛲", "U+26F2 FOUNTAIN"),
            ("⛵", "U+26F5 SAILBOAT"),
            ("⛺", "U+26FA TENT"),
            ("⛽", "U+26FD FUEL PUMP"),
            ("✅", "U+2705 WHITE HEAVY CHECK MARK"),
            ("✊", "U+270A RAISED FIST"),
            ("✨", "U+2728 SPARKLES"),
            ("❌", "U+274C CROSS MARK"),
            ("❓", "U+2753 QUESTION MARK ORNAMENT"),
            ("❗", "U+2757 HEAVY EXCLAMATION MARK SYMBOL"),
            ("➕", "U+2795 HEAVY PLUS SIGN"),
            ("➰", "U+27B0 CURLY LOOP"),
            ("➿", "U+27BF DOUBLE CURLY LOOP"),
            ("⬛", "U+2B1B BLACK LARGE SQUARE"),
            ("⭐", "U+2B50 WHITE MEDIUM STAR"),
            ("⭕", "U+2B55 HEAVY LARGE CIRCLE"),
        ]
        let supplementary: [(String, String)] = [
            ("🀄", "U+1F004 MAHJONG TILE RED DRAGON"),
            ("🃏", "U+1F0CF PLAYING CARD BLACK JOKER"),
            ("🆎", "U+1F18E NEGATIVE SQUARED AB"),
            ("🈁", "U+1F201 SQUARED KATAKANA KOKO"),
            ("🌀", "U+1F300 CYCLONE"),
            ("🏴", "U+1F3F4 BLACK FLAG"),
            ("🏸", "U+1F3F8 BADMINTON RACQUET AND SHUTTLECOCK"),
            ("🐇", "U+1F407 RABBIT FACE"),
            ("🐾", "U+1F43E PAW PRINTS"),
            ("👀", "U+1F440 EYES"),
            ("😀", "U+1F600 GRINNING FACE"),
            ("🚀", "U+1F680 ROCKET"),
            ("🤖", "U+1F916 ROBOT FACE"),
            ("🦄", "U+1F984 UNICORN FACE"),
            ("🩵", "U+1FA75 LIGHT BLUE HEART (Emoji 15.0)"),
            ("🫠", "U+1FAE0 MELTING FACE (Emoji 14.0)"),
            ("🫩", "U+1FAE9 FACE WITH BAGS UNDER EYES (Emoji 16.0)"),
            ("🫸", "U+1FAF8 RIGHTWARDS PUSHING HAND (Emoji 15.0)"),
        ]
        for (glyph, note) in bmp + supplementary {
            assertWidth(glyph, 2, note)
            guard glyph.unicodeScalars.count == 1, let value = glyph.unicodeScalars.first else {
                XCTFail("\(note)：样例应为单个标量")
                continue
            }
            XCTAssertTrue(TermWidthTable.isEmojiPresentation(value), "\(note) 应属于 Emoji_Presentation=Yes")
            XCTAssertTrue(TermWidthTable.isEmoji(value), "\(note) 应属于 Emoji=Yes")
        }
    }

    func testDefaultTextPresentationEmojiAreNarrowUntilVS16() {
        let cases: [(String, String)] = [
            ("⏭", "U+23ED NEXT TRACK BUTTON"),
            ("⏮", "U+23EE LAST TRACK BUTTON"),
            ("⏯", "U+23EF PLAY OR PAUSE BUTTON"),
            ("⏏", "U+23CF EJECT SYMBOL"),
            ("⏸", "U+23F8 PAUSE BUTTON"),
            ("⏹", "U+23F9 STOP BUTTON"),
            ("⏺", "U+23FA RECORD BUTTON"),
            ("🌡", "U+1F321 THERMOMETER"),
            ("🏳", "U+1F3F3 WAVING WHITE FLAG"),
            ("🅰", "U+1F170 NEGATIVE SQUARED LATIN CAPITAL LETTER A"),
            ("❤", "U+2764 RED HEART"),
            ("☺", "U+263A SMILING FACE"),
            ("☝", "U+261D INDEX POINTING UP"),
            ("✌", "U+270C VICTORY HAND"),
            ("✈", "U+2708 AIRPLANE"),
            ("☀", "U+2600 BLACK SUN WITH RAYS"),
            ("☁", "U+2601 CLOUD"),
            ("©", "U+00A9 COPYRIGHT SIGN"),
            ("®", "U+00AE REGISTERED SIGN"),
            ("™", "U+2122 TRADE MARK SIGN"),
            ("‼", "U+203C DOUBLE EXCLAMATION MARK"),
            ("⁉", "U+2049 EXCLAMATION QUESTION MARK"),
            ("ℹ", "U+2139 INFORMATION SOURCE"),
            ("➡", "U+27A1 BLACK RIGHTWARDS ARROW"),
        ]
        for (glyph, note) in cases {
            guard glyph.unicodeScalars.count == 1, let value = glyph.unicodeScalars.first else {
                XCTFail("\(note)：样例应为单个标量")
                continue
            }
            XCTAssertTrue(TermWidthTable.isEmoji(value), "\(note) 应为 Emoji=Yes")
            XCTAssertFalse(TermWidthTable.isEmojiPresentation(value), "\(note) 不应属于 Emoji_Presentation=Yes")
            XCTAssertFalse(TermWidthTable.isWideOrFullwidth(value), "\(note) 不应属于 East_Asian_Width W/F")
            assertWidth(glyph, 1, "\(note) 默认文本呈现占 1 列")
            assertWidth(glyph + "\u{FE0F}", 2, "\(note) + VS16 占 2 列")
        }
        // ✓ 不在 Emoji=Yes 集合中，但 VS16 规则同样把它提升为 2 列（既有行为）。
        XCTAssertFalse(TermWidthTable.isEmoji(scalar(0x2713)))
        XCTAssertFalse(TermWidthTable.isEmojiPresentation(scalar(0x2713)))
        assertWidth("✓\u{FE0F}", 2, "U+2713 + VS16")
    }

    func testVS15KeepsDefaultTextPresentationNarrow() {
        let cases: [(String, String)] = [
            ("❤", "U+2764 RED HEART"),
            ("⏭", "U+23ED NEXT TRACK BUTTON"),
            ("⏏", "U+23CF EJECT SYMBOL"),
            ("🌡", "U+1F321 THERMOMETER"),
            ("☝", "U+261D INDEX POINTING UP"),
            ("©", "U+00A9 COPYRIGHT SIGN"),
        ]
        for (glyph, note) in cases {
            assertWidth(glyph + "\u{FE0E}", 1, "\(note) + VS15 保持文本呈现占 1 列")
        }
    }

    // MARK: - East_Asian_Width

    func testEastAsianWidthWideAndFullwidthAreTwoColumns() {
        let cases: [(String, String)] = [
            ("你", "U+4F60 CJK UNIFIED IDEOGRAPH-4F60 (W)"),
            ("中", "U+4E2D CJK UNIFIED IDEOGRAPH-4E2D (W)"),
            ("あ", "U+3042 HIRAGANA LETTER A (W)"),
            ("ア", "U+30A2 KATAKANA LETTER A (W)"),
            ("한", "U+D55C HANGUL SYLLABLE HAN (W)"),
            ("가", "U+AC00 HANGUL SYLLABLE GA (W)"),
            ("힣", "U+D7A3 HANGUL SYLLABLE HIH (W)"),
            ("\u{1100}", "U+1100 HANGUL CHOSEONG KIYEOK (W)"),
            ("Ａ", "U+FF21 FULLWIDTH LATIN CAPITAL LETTER A (F)"),
            ("！", "U+FF01 FULLWIDTH EXCLAMATION MARK (F)"),
            ("，", "U+FF0C FULLWIDTH COMMA (F)"),
            ("０", "U+FF10 FULLWIDTH DIGIT ZERO (F)"),
            ("\u{3000}", "U+3000 IDEOGRAPHIC SPACE (F)"),
            ("、", "U+3001 IDEOGRAPHIC COMMA (W)"),
            ("。", "U+3002 IDEOGRAPHIC FULL STOP (W)"),
            ("☰", "U+2630 TRIGRAM FOR HEAVEN (W)，旧近似区间遗漏"),
            ("⚊", "U+268A MONOGRAM FOR YANG (W)，旧近似区间遗漏"),
            ("㐀", "U+3400 CJK UNIFIED IDEOGRAPH EXTENSION A (W)"),
            (text(0xF900), "U+F900 CJK COMPATIBILITY IDEOGRAPH-F900 (W)"),
            (text(0x20000), "U+20000 CJK UNIFIED IDEOGRAPH EXTENSION B (W)"),
            (text(0x2EBF0), "U+2EBF0 CJK UNIFIED IDEOGRAPH EXTENSION I (W)"),
            (text(0x2F800), "U+2F800 CJK COMPATIBILITY IDEOGRAPH SUPPLEMENT (W)"),
            (text(0x30000), "U+30000 CJK UNIFIED IDEOGRAPH EXTENSION G (W)"),
            (text(0x31350), "U+31350 CJK UNIFIED IDEOGRAPH EXTENSION H (W)"),
            (text(0x323AF), "U+323AF CJK UNIFIED IDEOGRAPH EXTENSION H (W)"),
            (text(0x2FFFD), "U+2FFFD 保留码点，平面 2 的 EAW 默认 W"),
            (text(0x3FFFD), "U+3FFFD 保留码点，平面 3 的 EAW 默认 W"),
        ]
        for (glyph, note) in cases {
            assertWidth(glyph, 2, note)
            guard glyph.unicodeScalars.count == 1, let value = glyph.unicodeScalars.first else {
                XCTFail("\(note)：样例应为单个标量")
                continue
            }
            XCTAssertTrue(TermWidthTable.isWideOrFullwidth(value), "\(note) 应在 East_Asian_Width W/F 表中")
        }
    }

    func testCJKAndHangulWideBlocksAreCompletelyCovered() {
        let blocks: [(UInt32, UInt32, String)] = [
            (0x1100, 0x115F, "Hangul Jamo"),
            (0x3400, 0x4DBF, "CJK Unified Ideographs Extension A"),
            (0x4E00, 0x9FFF, "CJK Unified Ideographs"),
            (0xF900, 0xFAFF, "CJK Compatibility Ideographs"),
            (0xAC00, 0xD7A3, "Hangul Syllables"),
            (0x20000, 0x2FFFD, "Plane 2 CJK ideographs (含保留码点)"),
            (0x30000, 0x3FFFD, "Plane 3 CJK ideographs (含保留码点)"),
            (0xFF01, 0xFF60, "Fullwidth ASCII variants / punctuation"),
            (0xFFE0, 0xFFE6, "Fullwidth symbol variants"),
        ]
        for (start, end, name) in blocks {
            var missing: [UInt32] = []
            for value in start...end where !TermWidthTable.isWideOrFullwidth(scalar(value)) {
                missing.append(value)
            }
            XCTAssertEqual(missing.count, 0, "\(name) U+\(String(start, radix: 16, uppercase: true))..U+\(String(end, radix: 16, uppercase: true)) 存在非 W/F 缺口")
        }
    }

    func testPlaneEndNoncharactersFollowEastAsianWidthNeutralDefault() {
        // UAX #11 的平面 2/3 默认 W 只覆盖到 U+2FFFD / U+3FFFD；末尾的 noncharacter 为 N。
        for value: UInt32 in [0x2FFFE, 0x2FFFF, 0x3FFFE, 0x3FFFF] {
            let note = "U+\(String(value, radix: 16, uppercase: true)) noncharacter"
            XCTAssertFalse(TermWidthTable.isWideOrFullwidth(scalar(value)), "\(note) 不应在 W/F 表中")
            assertWidth(text(value), 1, "\(note) 按 Neutral 占 1 列")
        }
    }

    func testAmbiguousWidthCharactersAreSingleColumn() {
        let cases: [(String, String)] = [
            ("α", "U+03B1 GREEK SMALL LETTER ALPHA (A)"),
            ("·", "U+00B7 MIDDLE DOT (A)"),
            ("Ω", "U+03A9 GREEK CAPITAL LETTER OMEGA (A)"),
            ("★", "U+2605 BLACK STAR (A)"),
            ("※", "U+203B REFERENCE MARK (A)"),
            ("§", "U+00A7 SECTION SIGN (A)"),
            ("Ж", "U+0416 CYRILLIC CAPITAL LETTER ZHE (A)"),
            ("é", "U+00E9 LATIN SMALL LETTER E WITH ACUTE (A)"),
            ("€", "U+20AC EURO SIGN (A)"),
            ("→", "U+2192 RIGHTWARDS ARROW (A)"),
            ("™", "U+2122 TRADE MARK SIGN (A)"),
            ("◀", "U+25C0 BLACK LEFT-POINTING TRIANGLE (A, 默认文本 emoji)"),
            ("▶", "U+25B6 BLACK RIGHT-POINTING TRIANGLE (A, 默认文本 emoji)"),
        ]
        for (glyph, note) in cases {
            assertWidth(glyph, 1, note)
            guard glyph.unicodeScalars.count == 1, let value = glyph.unicodeScalars.first else {
                XCTFail("\(note)：样例应为单个标量")
                continue
            }
            XCTAssertFalse(TermWidthTable.isWideOrFullwidth(value), "\(note) 的 Ambiguous 不应进入 W/F 表")
        }
    }

    func testNarrowNeutralAndHalfwidthCharactersAreSingleColumn() {
        let cases: [(String, String)] = [
            ("A", "U+0041 LATIN CAPITAL LETTER A (Na)"),
            (" ", "U+0020 SPACE (Na)"),
            ("ｱ", "U+FF71 HALFWIDTH KATAKANA LETTER A (H)"),
            ("｡", "U+FF61 HALFWIDTH IDEOGRAPHIC FULL STOP (H)"),
            ("ﾡ", "U+FFA1 HALFWIDTH HANGUL LETTER KIYEOK (H)"),
            ("ñ", "U+00F1 LATIN SMALL LETTER N WITH TILDE (N)"),
            ("✓", "U+2713 CHECK MARK (N)"),
            ("©", "U+00A9 COPYRIGHT SIGN (N, 默认文本 emoji)"),
            ("🌡", "U+1F321 THERMOMETER (N, 默认文本 emoji)"),
        ]
        for (glyph, note) in cases {
            assertWidth(glyph, 1, note)
            guard glyph.unicodeScalars.count == 1, let value = glyph.unicodeScalars.first else {
                XCTFail("\(note)：样例应为单个标量")
                continue
            }
            XCTAssertFalse(TermWidthTable.isWideOrFullwidth(value), "\(note) 不应进入 W/F 表")
        }
    }

    // MARK: - 组合标记、变体选择符与 emoji 序列

    func testCombiningMarksAndExtendersDoNotOccupyColumnsAlone() {
        let zeroWidth: [(String, String)] = [
            ("\u{0301}", "U+0301 COMBINING ACUTE ACCENT"),
            ("\u{0308}", "U+0308 COMBINING DIAERESIS"),
            ("\u{FE0E}", "U+FE0E VARIATION SELECTOR-15"),
            ("\u{FE0F}", "U+FE0F VARIATION SELECTOR-16"),
            ("\u{E0100}", "U+E0100 VARIATION SELECTOR-17"),
            ("\u{200D}", "U+200D ZERO WIDTH JOINER"),
            ("\u{20E3}", "U+20E3 COMBINING ENCLOSING KEYCAP"),
            ("\u{1F3FB}", "U+1F3FB EMOJI MODIFIER FITZPATRICK TYPE-1-2"),
            ("\u{1F3FF}", "U+1F3FF EMOJI MODIFIER FITZPATRICK TYPE-6"),
        ]
        assertAllWidth(0, zeroWidth)

        assertWidth("e\u{0301}", 1, "窄基底 e + 组合重音仍占 1 列")
        assertWidth("a\u{0308}", 1, "窄基底 a + 组合分音符仍占 1 列")
        assertWidth("é", 1, "U+00E9 预组合字符占 1 列")
        assertWidth("你\u{0301}", 2, "宽基底 CJK + 组合重音仍占 2 列")
        assertWidth("😀\u{0301}", 2, "emoji 基底 + 组合重音仍占 2 列")
    }

    func testEmojiSequencesAreTwoColumns() {
        let zwj: [(String, String)] = [
            ("👨‍👩‍👧‍👦", "ZWJ 家庭 U+1F468 ZWJ U+1F469 ZWJ U+1F467 ZWJ U+1F466"),
            ("👨‍👩‍👧", "ZWJ 家庭 U+1F468 ZWJ U+1F469 ZWJ U+1F467"),
            ("👩‍💻", "ZWJ 序列 U+1F469 ZWJ U+1F4BB"),
            ("🏳️‍🌈", "彩虹旗 U+1F3F3 VS16 ZWJ U+1F308"),
            ("❤️‍🔥", "爱心火焰 U+2764 VS16 ZWJ U+1F525"),
            ("❤\u{200D}🔥", "默认文本 Emoji 基底 U+2764 ZWJ U+1F525（无 VS16）"),
        ]
        let skinTones: [(String, String)] = [
            ("👍🏽", "U+1F44D + U+1F3FD 中肤色"),
            ("👍🏻", "U+1F44D + U+1F3FB 浅肤色"),
            ("👋🏿", "U+1F44B + U+1F3FF 深肤色"),
            ("☝🏽", "默认文本 Emoji 基底 U+261D + U+1F3FD"),
            ("✌🏿", "默认文本 Emoji 基底 U+270C + U+1F3FF"),
        ]
        let flags: [(String, String)] = [
            ("🇨🇳", "U+1F1E8 U+1F1F3 区域指示符成对"),
            ("🇺🇸", "U+1F1FA U+1F1F8 区域指示符成对"),
            ("🇯🇵", "U+1F1EF U+1F1F5 区域指示符成对"),
            ("🏴󠁧󠁢󠁥󠁮󠁧󠁿", "U+1F3F4 + tag 序列（英格兰）"),
            ("🏴󠁧󠁢󠁳󠁣󠁴󠁿", "U+1F3F4 + tag 序列（苏格兰）"),
        ]
        let keycaps: [(String, String)] = [
            ("1️⃣", "U+0031 U+FE0F U+20E3 keycap"),
            ("1\u{20E3}", "U+0031 U+20E3 无 VS16 的 keycap"),
            ("#\u{20E3}", "U+0023 U+20E3 keycap"),
            ("*\u{20E3}", "U+002A U+20E3 keycap"),
            ("0\u{20E3}", "U+0030 U+20E3 keycap"),
            ("9\u{20E3}", "U+0039 U+20E3 keycap"),
        ]
        assertAllWidth(2, zwj + skinTones + flags + keycaps)

        assertWidth("🇦", 1, "单个区域指示符不成对占 1 列")
        assertWidth("🇿", 1, "单个区域指示符不成对占 1 列")
        assertWidth("1", 1, "裸 ASCII 数字不按 keycap 计宽")
        assertWidth("a\u{20E3}", 1, "非 emoji 基底 + keycap 不按 emoji 序列计宽")
    }

    // MARK: - 与 TermScreen 集成

    func testTermScreenPlacesGlyphsUsingUnicodeWidths() {
        let screen = TermScreen(cols: 24, rows: 4)
        screen.feed("A⏭⏏🌡B")
        XCTAssertEqual(screen.cursorX, 5, "五个默认文本字符各占 1 列")
        let first = screen.lines[0]
        XCTAssertEqual(first[0].ch, "A")
        XCTAssertEqual(first[1].ch, "⏭")
        XCTAssertEqual(first[1].displayWidth, 1)
        XCTAssertEqual(first[2].ch, "⏏")
        XCTAssertEqual(first[2].displayWidth, 1)
        XCTAssertEqual(first[3].ch, "🌡")
        XCTAssertEqual(first[3].displayWidth, 1)
        XCTAssertEqual(first[4].ch, "B")
        for x in 0..<5 { XCTAssertFalse(first[x].isWideContinuation) }

        screen.feed("\r\n")
        screen.feed("⏭\u{FE0F}🌡\u{FE0F}😀")
        XCTAssertEqual(screen.cursorX, 6, "VS16 提升后的两个字符与 😀 各占 2 列")
        let second = screen.lines[1]
        XCTAssertEqual(second[0].ch, "⏭\u{FE0F}")
        XCTAssertEqual(second[0].displayWidth, 2)
        XCTAssertTrue(second[1].isWideContinuation)
        XCTAssertEqual(second[2].ch, "🌡\u{FE0F}")
        XCTAssertEqual(second[2].displayWidth, 2)
        XCTAssertTrue(second[3].isWideContinuation)
        XCTAssertEqual(second[4].ch, "😀")
        XCTAssertEqual(second[4].displayWidth, 2)
        XCTAssertTrue(second[5].isWideContinuation)

        screen.feed("\r\n")
        screen.feed("👨‍👩‍👧‍👦🇨🇳👍🏽1️⃣")
        XCTAssertEqual(screen.cursorX, 8, "ZWJ 家庭、国旗、肤色、keycap 各占 2 列")
        let third = screen.lines[2]
        for x in stride(from: 0, to: 8, by: 2) {
            XCTAssertEqual(third[x].displayWidth, 2, "列 \(x) 应为宽字符")
            XCTAssertTrue(third[x + 1].isWideContinuation, "列 \(x + 1) 应为续格")
        }
    }

    // MARK: - 生成表元数据与结构一致性（Unicode 16.0.0）

    func testGeneratedTableMetadataMatchesPinnedUnicode16Sources() {
        XCTAssertEqual(TermWidthTable.unicodeVersion, "16.0.0")
        XCTAssertEqual(TermWidthTable.emojiDataSHA256,
                       "f1365a5173eee18e1f98b240cdc492e84a25f1ce7e0c9d1094eb29c41a22696a")
        XCTAssertEqual(TermWidthTable.eastAsianWidthSHA256,
                       "43adc76c0686a42cb370764eb8cfe2b2a45b10b855e5572a2db4a0eecce15d5b")
    }

    func testRangeTablesAreCanonicalAndHaveExpectedSizes() {
        let expected: [(name: String, ranges: [UInt64], rangeCount: Int, codePoints: Int)] = [
            ("Emoji_Presentation", TermWidthTable.emojiPresentationRanges, 80, 1212),
            ("Emoji", TermWidthTable.emojiRanges, 150, 1431),
            ("East_Asian_Width W/F", TermWidthTable.wideRanges, 122, 182719),
        ]
        for table in expected {
            XCTAssertEqual(table.ranges.count, table.rangeCount, "\(table.name) 区间数")
            XCTAssertEqual(codePointCount(table.ranges), table.codePoints, "\(table.name) 码点数")
            var previousEnd: UInt32?
            for packed in table.ranges {
                let range = unpack(packed)
                XCTAssertLessThanOrEqual(range.start, range.end, "\(table.name) 区间起点大于终点")
                XCTAssertLessThanOrEqual(range.end, 0x10FFFF, "\(table.name) 超出 Unicode 标量上界")
                if let previousEnd = previousEnd {
                    XCTAssertGreaterThan(UInt64(range.start), UInt64(previousEnd) + 1,
                                         "\(table.name) 区间必须有序、互不重叠且已合并相邻区间")
                }
                previousEnd = range.end
            }
        }
    }

    func testBinarySearchMembershipMatchesRangeBoundaries() {
        for table in allTables {
            XCTAssertFalse(table.ranges.isEmpty, "\(table.name) 不应为空")
            for packed in table.ranges {
                let range = unpack(packed)
                XCTAssertTrue(TermWidthTable.contains(range.start, in: table.ranges), "\(table.name) 起点应命中")
                XCTAssertTrue(TermWidthTable.contains(range.end, in: table.ranges), "\(table.name) 终点应命中")
                if range.start > 0 {
                    XCTAssertFalse(TermWidthTable.contains(range.start - 1, in: table.ranges),
                                   "\(table.name) 起点前一个码点不应命中")
                }
                if range.end < 0x10FFFF {
                    XCTAssertFalse(TermWidthTable.contains(range.end + 1, in: table.ranges),
                                   "\(table.name) 终点后一个码点不应命中")
                }
                if range.start < range.end {
                    let middle = range.start + (range.end - range.start) / 2
                    XCTAssertTrue(TermWidthTable.contains(middle, in: table.ranges), "\(table.name) 区间内部应命中")
                }
            }
            XCTAssertFalse(TermWidthTable.contains(0x110000, in: table.ranges), "\(table.name) 超界码点不应命中")
        }
        XCTAssertFalse(TermWidthTable.contains(0x41, in: []), "空表不应命中任何码点")
    }

    func testEmojiPresentationRangesAreEmojiAndOnlyRegionalIndicatorsLackWideWidth() {
        var notEmoji: [UInt32] = []
        var outsideWide: [UInt32] = []
        for packed in TermWidthTable.emojiPresentationRanges {
            let range = unpack(packed)
            for value in range.start...range.end {
                let current = scalar(value)
                if !TermWidthTable.isEmoji(current) { notEmoji.append(value) }
                if !TermWidthTable.isWideOrFullwidth(current) { outsideWide.append(value) }
            }
        }
        XCTAssertEqual(notEmoji, [], "每个 Emoji_Presentation=Yes 码点都应属于 Emoji=Yes")
        XCTAssertEqual(outsideWide, Array(UInt32(0x1F1E6)...UInt32(0x1F1FF)),
                       "Unicode 16.0.0 中属于 Emoji_Presentation 但不在 W/F 表的应只有 26 个区域指示符")
    }

    func testEveryEmojiPresentationCodePointFollowsWidthRule() {
        var mismatches: [String] = []
        for packed in TermWidthTable.emojiPresentationRanges {
            let range = unpack(packed)
            for value in range.start...range.end {
                let measured = TermScreen.Cell.measureDisplayWidth(Character(String(scalar(value))))
                let expected: Int
                if (0x1F1E6...0x1F1FF).contains(value) {
                    expected = 1 // 单个区域指示符未成对，占 1 列
                } else if (0x1F3FB...0x1F3FF).contains(value) {
                    expected = 0 // 肤色修饰符不独立占宽，附着到 emoji 基底后整体占 2 列
                } else {
                    expected = 2
                }
                if measured != expected {
                    mismatches.append("U+\(String(value, radix: 16, uppercase: true)): got \(measured), expected \(expected)")
                }
            }
        }
        XCTAssertEqual(mismatches, [], "Emoji_Presentation 表中每个码点的实测宽度都应符合规则")
    }

    func testWideTableRangeBoundariesMeasureTwoColumns() {
        for packed in TermWidthTable.wideRanges {
            let range = unpack(packed)
            for value in [range.start, range.end] {
                let measured = TermScreen.Cell.measureDisplayWidth(Character(String(scalar(value))))
                let expected = (0x1F3FB...0x1F3FF).contains(value) ? 0 : 2
                XCTAssertEqual(measured, expected, "U+\(String(value, radix: 16, uppercase: true)) W/F 边界宽度")
            }
        }
    }
}
