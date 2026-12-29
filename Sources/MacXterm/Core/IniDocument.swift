import Foundation

/// INI 行：节 / 键值 / 原始行（空行或注释）。
public enum IniLine: Equatable, Hashable {
    case section(String)
    case entry(key: String, value: String)
    case raw(String)
}

/// INI 文档：逐字节切行，Latin-1 保真映射，保留 BOM 与 CRLF。
public struct IniDocument: Equatable, Hashable {
    public var lines: [IniLine]
    public var hasBOM: Bool
    public var crlf: Bool

    public init(lines: [IniLine] = [], hasBOM: Bool = false, crlf: Bool = true) {
        self.lines = lines
        self.hasBOM = hasBOM
        self.crlf = crlf
    }

    /// 从字节流解析。按字节切行（GBK 双字节第二字节可能落在 0x0A/0x0D）。
    public static func parse(_ bytes: [UInt8]) -> IniDocument {
        var hasBOM = false
        var body = bytes
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            hasBOM = true
            body = Array(bytes[3...])
        }
        let crlf = findEOL(body) == .crlf
        var lines: [IniLine] = []
        for rawLine in splitLines(body) {
            let text = gbkDecode(rawLine)
            if text.isEmpty || text.hasPrefix(";") || text.hasPrefix("#") {
                lines.append(.raw(text))
            } else if text.hasPrefix("[") && text.hasSuffix("]") {
                lines.append(.section(text))
            } else if let eq = text.firstIndex(of: "=") {
                let key = String(text[..<eq])
                let value = String(text[text.index(after: eq)...])
                lines.append(.entry(key: key, value: value))
            } else {
                lines.append(.raw(text))
            }
        }
        return IniDocument(lines: lines, hasBOM: hasBOM, crlf: crlf)
    }

    public static func parse(data: Data) -> IniDocument {
        parse([UInt8](data))
    }

    /// 按原始换行风格与 BOM 重新编码（Latin-1 逐字节保真）。
    public func encode() -> [UInt8] {
        var out: [UInt8] = []
        if hasBOM { out.append(contentsOf: [0xEF, 0xBB, 0xBF]) }
        let eol: [UInt8] = crlf ? [0x0D, 0x0A] : [0x0A]
        for line in lines {
            let text: String
            switch line {
            case .section(let s), .raw(let s): text = s
            case .entry(let k, let v): text = k + "=" + v
            }
            for scalar in text.unicodeScalars {
                let cp = scalar.value
                if cp <= 0xFF {
                    out.append(UInt8(cp))
                } else {
                    // decode 只产生 <=0xFF 的码点；理论不会到这里
                    out.append(UInt8(ascii: "?"))
                }
            }
            out.append(contentsOf: eol)
        }
        return out
    }

    /// 遍历指定节的 key/value。
    public func entries(in section: String) -> [(key: String, value: String)] {
        let target = "[\(section)]"
        var inSection = false
        var result: [(String, String)] = []
        for line in lines {
            switch line {
            case .section(let s):
                inSection = s.caseInsensitiveCompare(target) == .orderedSame
            case .entry(let k, let v):
                if inSection { result.append((k, v)) }
            case .raw:
                break
            }
        }
        return result
    }

    /// 替换指定节内容，保留 SubRep/ImgNum 与其他节。
    public mutating func replace(section: String, with entries: [(key: String, value: String)]) {
        let target = "[\(section)]"
        var out: [IniLine] = []
        var inSection = false
        var inserted = false

        for line in lines {
            switch line {
            case .section(let s):
                if inSection && !inserted {
                    out.append(contentsOf: entries.map { .entry(key: $0.key, value: $0.value) })
                    inserted = true
                }
                inSection = s.caseInsensitiveCompare(target) == .orderedSame
                out.append(line)
            case .entry(let k, let v):
                if inSection && k != "SubRep" && k != "ImgNum" { continue }
                out.append(.entry(key: k, value: v))
            case .raw:
                out.append(line)
            }
        }
        if inSection && !inserted {
            out.append(contentsOf: entries.map { .entry(key: $0.key, value: $0.value) })
            inserted = true
        }
        if !inserted {
            out.append(.section(target))
            out.append(.entry(key: "SubRep", value: ""))
            out.append(.entry(key: "ImgNum", value: String(entries.count)))
            out.append(contentsOf: entries.map { .entry(key: $0.key, value: $0.value) })
        }
        lines = out
    }
}

// MARK: - 字节层工具

private enum EOL { case crlf, lf }

private func findEOL(_ bytes: [UInt8]) -> EOL? {
    var i = 0
    while i < bytes.count {
        if bytes[i] == 0x0D && i + 1 < bytes.count && bytes[i + 1] == 0x0A { return .crlf }
        if bytes[i] == 0x0A { return .lf }
        i += 1
    }
    return nil
}

private func splitLines(_ bytes: [UInt8]) -> [[UInt8]] {
    var result: [[UInt8]] = []
    var current: [UInt8] = []
    var i = 0
    while i < bytes.count {
        let b = bytes[i]
        if b == 0x0D {
            if i + 1 < bytes.count && bytes[i + 1] == 0x0A { i += 1 }
            result.append(current)
            current = []
        } else if b == 0x0A {
            result.append(current)
            current = []
        } else {
            current.append(b)
        }
        i += 1
    }
    if !current.isEmpty { result.append(current) }
    return result
}

/// GBK 解码：ASCII 直通 + 常用双字节区间；非法尾字节时首字节按 Latin-1 原样保留。
/// 这里逐字节映射到 Latin-1 码点，保证逐字节往返保真（GB18030 四字节序列等也不会丢字节）。
private func gbkDecode(_ bytes: [UInt8]) -> String {
    var scalars = String.UnicodeScalarView()
    var i = 0
    while i < bytes.count {
        let b = bytes[i]
        if b < 0x80 {
            scalars.append(UnicodeScalar(b))
            i += 1
        } else if i + 1 < bytes.count && b >= 0x81 && b <= 0xFE {
            let b2 = bytes[i + 1]
            if (b2 >= 0x40 && b2 <= 0x7E) || (b2 >= 0x80 && b2 <= 0xFE) {
                // 用两个 Latin-1 码点占位，编码时逐字节还原
                scalars.append(UnicodeScalar(b))
                scalars.append(UnicodeScalar(b2))
                i += 2
            } else {
                // U+FFFD 编码时会退化成 "?" 丢失首字节；改为原样保留，尾字节下一轮独立解码
                scalars.append(UnicodeScalar(b))
                i += 1
            }
        } else {
            scalars.append(UnicodeScalar(b))
            i += 1
        }
    }
    return String(scalars)
}
