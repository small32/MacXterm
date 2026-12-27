import Foundation
import Crypto
import Security

/// SSH 线协议整数/字符串读写工具。
struct SSHWire {
    static func writeUInt32(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    static func writeString(_ bytes: Data, to data: inout Data) {
        writeUInt32(UInt32(bytes.count), to: &data)
        data.append(bytes)
    }

    static func writeString(_ text: String, to data: inout Data) {
        writeString(Data(text.utf8), to: &data)
    }

    static func writeMPInt(_ bytes: Data, to data: inout Data) {
        var value = Array(bytes)
        while value.count > 1, value.first == 0 { value.removeFirst() }
        if let first = value.first, first & 0x80 != 0 { value.insert(0, at: 0) }
        writeString(Data(value), to: &data)
    }

    static func readMPInt(_ bytes: Data) -> Data? {
        var value = Array(bytes)
        if let first = value.first, first & 0x80 != 0 { return nil }
        while value.count > 1, value.first == 0 { value.removeFirst() }
        return Data(value)
    }
}

/// 不含私钥材料的 SSH 公钥算法标识与线格式。
struct SSHPublicKeyInfo: Equatable {
    var algorithm: String
    var blob: Data
    static func rsa(n: Data, e: Data) -> SSHPublicKeyInfo {
        var blob = Data()
        SSHWire.writeString("ssh-rsa", to: &blob)
        SSHWire.writeMPInt(e, to: &blob)
        SSHWire.writeMPInt(n, to: &blob)
        return SSHPublicKeyInfo(algorithm: "ssh-rsa", blob: blob)
    }

    /// 按服务器支持的签名算法列表选择本公钥可用的签名算法（RFC 8332 优先 SHA-2）。
    func signatureAlgorithm(for offered: Set<String>) -> String? {
        if algorithm == "ssh-rsa" {
            for candidate in ["rsa-sha2-512", "rsa-sha2-256"] where offered.contains(candidate) {
                return candidate
            }
            return offered.contains("ssh-rsa") ? "ssh-rsa" : nil
        }
        return offered.contains(algorithm) ? algorithm : nil
    }
}

/// 大端 SSH 线协议读取器。
struct SSHReader {
    private let data: Data
    private var offset = 0

    init(_ data: Data) { self.data = data }

    var isAtEnd: Bool { offset >= data.count }

    mutating func readBytes(count: Int) -> Data? {
        guard count >= 0, offset + count <= data.count else { return nil }
        let range = offset..<(offset + count)
        offset += count
        return data.subdata(in: range)
    }

    mutating func readUInt8() -> UInt8? {
        guard let bytes = readBytes(count: 1) else { return nil }
        return bytes.first
    }

    mutating func readUInt32() -> UInt32? {
        guard let bytes = readBytes(count: 4) else { return nil }
        return bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
    }

    mutating func readString() -> Data? {
        guard let length = readUInt32() else { return nil }
        return readBytes(count: Int(length))
    }

    mutating func readMPInt() -> Data? {
        guard let bytes = readString() else { return nil }
        return SSHWire.readMPInt(bytes)
    }
}

/// 仅用于导入 RSA 私钥时计算 CRT 参数的简单大端无符号整数运算。
enum SSHBigEndianMath {
    static func normalized(_ bytes: Data) -> [UInt8] {
        var value = Array(bytes)
        while value.count > 1, value.first == 0 { value.removeFirst() }
        return value.isEmpty ? [0] : value
    }

    static func compare(_ a: [UInt8], _ b: [UInt8]) -> Int {
        let x = normalized(Data(a)), y = normalized(Data(b))
        if x.count != y.count { return x.count < y.count ? -1 : 1 }
        for i in 0..<x.count where x[i] != y[i] {
            return x[i] < y[i] ? -1 : 1
        }
        return 0
    }

    /// 假设 a >= b。
    static func subtract(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        let x = normalized(Data(a)), y = normalized(Data(b))
        var result = x
        var borrow = 0
        var j = y.count - 1
        var i = x.count - 1
        while i >= 0 {
            var diff = Int(result[i]) - borrow - (j >= 0 ? Int(y[j]) : 0)
            if diff < 0 { diff += 256; borrow = 1 } else { borrow = 0 }
            result[i] = UInt8(diff)
            i -= 1
            j -= 1
        }
        return normalized(Data(result))
    }

    /// 大端无符号整数取模（逐位移位减法）。
    static func mod(_ dividend: Data, _ modulus: Data) -> Data {
        let m = normalized(modulus)
        guard m != [0] else { return Data([0]) }
        let d = normalized(dividend)
        var remainder: [UInt8] = [0]
        for byte in d {
            for shift in stride(from: 7, through: 0, by: -1) {
                let bit = (byte >> UInt8(shift)) & 1
                // remainder = remainder * 2 + bit
                var carry = Int(bit)
                for idx in stride(from: remainder.count - 1, through: 0, by: -1) {
                    let v = Int(remainder[idx]) * 2 + carry
                    remainder[idx] = UInt8(v & 0xff)
                    carry = v >> 8
                }
                if carry != 0 { remainder.insert(UInt8(carry), at: 0) }
                remainder = normalized(Data(remainder))
                if compare(remainder, m) >= 0 { remainder = subtract(remainder, m) }
            }
        }
        return Data(remainder)
    }
}

/// DER ASN.1 编码（仅用于 PKCS#1 RSA 私钥导入）。
enum SSHDER {
    static func length(_ value: Int) -> [UInt8] {
        if value < 0x80 { return [UInt8(value)] }
        var bytes: [UInt8] = []
        var n = value
        while n > 0 { bytes.insert(UInt8(n & 0xff), at: 0); n >>= 8 }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    static func tlv(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        [tag] + length(body.count) + body
    }

    static func integer(_ bytes: Data) -> [UInt8] {
        var value = Array(bytes)
        while value.count > 1, value.first == 0 { value.removeFirst() }
        if let first = value.first, first & 0x80 != 0 { value.insert(0, at: 0) }
        return tlv(0x02, value)
    }

    static func sequence(_ body: [UInt8]) -> [UInt8] {
        tlv(0x30, body)
    }
}

/// 安全框架导入的 RSA 私钥，仅用于 SSH 签名；不导出私钥材料。
/// 通过 vendored NIOSSH 的自定义签名入口接入认证；本类型负责解析与 PKCS#1 v1.5 签名。
public final class SSHRSAPrivateKey: @unchecked Sendable {
    /// SSH 公钥线格式（`string "ssh-rsa" + mpint e + mpint n`）。
    public let publicKeyBlob: Data
    public let keySizeBits: Int
    let publicKeyInfo: SSHPublicKeyInfo
    private let secKey: SecKey
    private let keySizeBytes: Int

    private init(secKey: SecKey, n: Data, e: Data) throws {
        self.secKey = secKey
        self.publicKeyInfo = .rsa(n: n, e: e)
        self.publicKeyBlob = publicKeyInfo.blob
        self.keySizeBits = n.count * 8
        self.keySizeBytes = SecKeyGetBlockSize(secKey)
        guard self.keySizeBytes >= 128 else {
            throw SSHError.keyLoadFailed("RSA 密钥长度不足（至少 1024 位）")
        }
    }

    /// 依据服务器宣告的算法列表选择签名算法（优先 rsa-sha2-512 / rsa-sha2-256）。
    public func preferredSignatureAlgorithm(offered: [String]) -> String? {
        publicKeyInfo.signatureAlgorithm(for: Set(offered))
    }

    /// 解析 OpenSSH 私钥段中密钥类型之后的 ssh-rsa 字段（n/e/d/iqmp/p/q）。
    static func parseOpenSSH(privateFields: Data) throws -> SSHRSAPrivateKey {
        var reader = SSHReader(privateFields)
        guard let n = reader.readMPInt(), let e = reader.readMPInt(), let d = reader.readMPInt(),
              let iqmp = reader.readMPInt(), let p = reader.readMPInt(), let q = reader.readMPInt() else {
            throw SSHError.keyLoadFailed("RSA 私钥字段不完整")
        }
        let keySizeBytes = n.count
        guard keySizeBytes >= 128, keySizeBytes <= 512 else {
            throw SSHError.keyLoadFailed("RSA 模数长度无效")
        }
        let pLength = (keySizeBytes + 1) / 2
        let qLength = keySizeBytes - pLength
        func pad(_ value: Data, to length: Int) -> Data {
            value.count < length ? Data(repeating: 0, count: length - value.count) + value : value
        }
        // OpenSSH 仅存 n,e,d,iqmp,p,q；PKCS#1 还要求 CRT 指数 dP=d mod (p-1)、dQ=d mod (q-1)。
        let pMinusOne = SSHBigEndianMath.subtract(Array(p), [1])
        let qMinusOne = SSHBigEndianMath.subtract(Array(q), [1])
        guard pMinusOne != [0], qMinusOne != [0] else {
            throw SSHError.keyLoadFailed("RSA 素因子无效")
        }
        let dP = SSHBigEndianMath.mod(d, Data(pMinusOne))
        let dQ = SSHBigEndianMath.mod(d, Data(qMinusOne))
        // PKCS#1 RSAPrivateKey 字段顺序：version,n,e,d,p,q,dP,dQ,qInv。
        let pkcs1 = SSHDER.sequence(
            SSHDER.integer(Data([0])) +
            SSHDER.integer(n) +
            SSHDER.integer(e) +
            SSHDER.integer(d) +
            SSHDER.integer(pad(p, to: pLength)) +
            SSHDER.integer(pad(q, to: qLength)) +
            SSHDER.integer(pad(dP, to: pLength)) +
            SSHDER.integer(pad(dQ, to: qLength)) +
            SSHDER.integer(pad(iqmp, to: pLength))
        )
        // SecKey 对 RSA 私钥要求 PKCS#1（RSAPrivateKey）DER，而不是外层 PKCS#8 包装。
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: keySizeBytes * 8
        ]
        var error: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(Data(pkcs1) as CFData, attributes as CFDictionary, &error) else {
            let detail = error?.takeRetainedValue().localizedDescription ?? "未知错误"
            throw SSHError.keyLoadFailed("RSA 私钥导入失败: \(detail)")
        }
        return try SSHRSAPrivateKey(secKey: secKey, n: n, e: e)
    }

    /// 按选定哈希算法对载荷做 RSASSA-PKCS1-v1_5 签名，返回 SSH 签名线格式 `string<alg> string<sig>`。
    /// 算法可为 `rsa-sha2-512`、`rsa-sha2-256` 或旧版 `ssh-rsa`（SHA-1）。
    public func signature(for payload: Data, algorithm: String) throws -> Data {
        let hash: [UInt8]
        let secAlg: SecKeyAlgorithm
        switch algorithm {
        case "ssh-rsa":
            hash = Array(Insecure.SHA1.hash(data: payload))
            secAlg = .rsaSignatureDigestPKCS1v15SHA1
        case "rsa-sha2-256":
            hash = Array(SHA256.hash(data: payload))
            secAlg = .rsaSignatureDigestPKCS1v15SHA256
        case "rsa-sha2-512":
            hash = Array(SHA512.hash(data: payload))
            secAlg = .rsaSignatureDigestPKCS1v15SHA512
        default:
            throw SSHError.authenticationFailed("不支持的 RSA 签名算法: \(algorithm)")
        }
        var error: Unmanaged<CFError>?
        guard let raw = SecKeyCreateSignature(secKey, secAlg, Data(hash) as CFData, &error) as Data? else {
            let detail = error?.takeRetainedValue().localizedDescription ?? "未知错误"
            throw SSHError.authenticationFailed("RSA 签名失败: \(detail)")
        }
        guard raw.count == keySizeBytes else {
            throw SSHError.authenticationFailed("RSA 签名长度无效")
        }
        var out = Data()
        SSHWire.writeString(algorithm, to: &out)
        SSHWire.writeString(raw, to: &out)
        return out
    }
}
