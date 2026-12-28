import Foundation
import Crypto
import NIOSSH

/// OpenSSH 私钥文件解析器：支持 Ed25519、ECDSA P-256/P-384/P-521 与 RSA，
/// 以及口令保护的 bcrypt + AES 私钥（aes128/192/256-ctr 与 aes128/192/256-cbc，纯 Swift 解密，见 `OpenSSHBcrypt`）。
/// RSA 返回自定义签名器（由 vendored NIOSSH 的自定义签名入口接入认证）。
/// 不打印、不落盘密钥内容；只用于把 `~/.ssh/id_*` 这类文件转成认证凭据。
public enum OpenSSHKey {
    public enum KeyAlgorithm: Equatable {
        case ed25519
        case ecdsaP256
        case ecdsaP384
        case ecdsaP521
        case rsa

        public var typeName: String {
            switch self {
            case .ed25519: return "ssh-ed25519"
            case .ecdsaP256: return "ecdsa-sha2-nistp256"
            case .ecdsaP384: return "ecdsa-sha2-nistp384"
            case .ecdsaP521: return "ecdsa-sha2-nistp521"
            case .rsa: return "ssh-rsa"
            }
        }
    }

    public struct ParsedKey {
        public let algorithm: KeyAlgorithm
        /// Ed25519/ECDSA 返回可直接交给 NIOSSH 的私钥；RSA 时为 nil。
        public let privateKey: NIOSSHPrivateKey?
        /// RSA 私钥（明文或已解密的 bcrypt 私钥）；其他算法为 nil。
        public let rsaKey: SSHRSAPrivateKey?

        internal init(algorithm: KeyAlgorithm, privateKey: NIOSSHPrivateKey? = nil, rsaKey: SSHRSAPrivateKey? = nil) {
            self.algorithm = algorithm
            self.privateKey = privateKey
            self.rsaKey = rsaKey
        }
    }

    /// 从私钥文件路径加载 NIOSSH 私钥（RSA 请使用 `parse(path:)`）。
    public static func load(path: String, passphrase: String? = nil) throws -> NIOSSHPrivateKey {
        let parsed = try parse(path: path, passphrase: passphrase)
        guard let key = parsed.privateKey else {
            throw SSHError.unsupported("RSA 私钥无法表示为 NIOSSHPrivateKey，请使用 OpenSSHKey.parse(path:)")
        }
        return key
    }

    /// 从 OpenSSH 私钥文本加载 NIOSSH 私钥（RSA 请使用 `parse(text:)`）。
    public static func load(text: String, passphrase: String? = nil) throws -> NIOSSHPrivateKey {
        let parsed = try parse(text: text, passphrase: passphrase)
        guard let key = parsed.privateKey else {
            throw SSHError.unsupported("RSA 私钥无法表示为 NIOSSHPrivateKey，请使用 OpenSSHKey.parse(text:)")
        }
        return key
    }

    /// 从 PEM 字节加载 NIOSSH 私钥（RSA 请使用 `parse(data:)`）。
    public static func load(data: Data, passphrase: String? = nil) throws -> NIOSSHPrivateKey {
        let parsed = try parse(data: data, passphrase: passphrase)
        guard let key = parsed.privateKey else {
            throw SSHError.unsupported("RSA 私钥无法表示为 NIOSSHPrivateKey，请使用 OpenSSHKey.parse(data:)")
        }
        return key
    }

    public static func parse(path: String, passphrase: String? = nil) throws -> ParsedKey {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw SSHError.keyLoadFailed("无法读取私钥文件: \(path)")
        }
        return try parse(data: data, passphrase: passphrase)
    }

    public static func parse(text: String, passphrase: String? = nil) throws -> ParsedKey {
        guard let data = text.data(using: .utf8) else {
            throw SSHError.keyLoadFailed("私钥文本编码无效")
        }
        return try parse(data: data, passphrase: passphrase)
    }

    public static func parse(data: Data, passphrase: String? = nil) throws -> ParsedKey {
        guard let text = String(data: data, encoding: .utf8) else {
            throw SSHError.keyLoadFailed("私钥不是文本格式")
        }
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init)
        guard lines.first?.contains("BEGIN OPENSSH PRIVATE KEY") == true else {
            throw SSHError.unsupported("仅支持 OpenSSH 私钥格式（-----BEGIN OPENSSH PRIVATE KEY-----）")
        }
        let base64Lines = lines.filter { !$0.hasPrefix("-----") }.joined()
        guard let payload = Data(base64Encoded: base64Lines) else {
            throw SSHError.keyLoadFailed("私钥 base64 无效")
        }
        return try parse(payload: payload, passphrase: passphrase)
    }

    // MARK: - 解析 openssh-key-v1

    private static let magic = "openssh-key-v1\u{0}"

    private static func parse(payload: Data, passphrase: String?) throws -> ParsedKey {
        var reader = BinaryReader(Data(payload))
        guard let magicBytes = reader.readBytes(count: magic.utf8.count),
              String(decoding: magicBytes, as: UTF8.self) == magic else {
            throw SSHError.keyLoadFailed("不是 openssh-key-v1 格式")
        }
        guard let cipher = reader.readString(),
              let kdf = reader.readString(),
              let kdfOptions = reader.readString() else { throw SSHError.keyLoadFailed("头部截断") }
        let cipherName = String(decoding: cipher, as: UTF8.self)
        let kdfName = String(decoding: kdf, as: UTF8.self)

        guard let nkeys = reader.readUInt32() else { throw SSHError.keyLoadFailed("缺少密钥数量") }
        guard nkeys == 1 else { throw SSHError.unsupported("仅支持单密钥文件") }
        guard let _ = reader.readString() else { throw SSHError.keyLoadFailed("缺少公钥段") }
        guard let privateBlock = reader.readString() else { throw SSHError.keyLoadFailed("缺少私钥段") }

        if cipherName == "none" {
            return try parsePrivateBlock(privateBlock, wasEncrypted: false)
        }
        guard kdfName == "bcrypt" else {
            throw SSHError.keyLoadFailed("不支持的私钥密钥派生方式: \(kdfName)")
        }
        guard let cipher = OpenSSHBcrypt.Cipher(name: cipherName) else {
            // 仅 chacha20-poly1305@openssh.com 仍未实现，保留系统 ssh 回退；3des-cbc 与 aes*-gcm 已纯 Swift 支持。
            throw SSHError.keyLoadFailed("暂不支持解密该 bcrypt 加密私钥的加密算法: \(cipherName)（当前支持 \(OpenSSHBcrypt.Cipher.supportedNames)）")
        }
        guard let passphrase, !passphrase.isEmpty else {
            throw SSHError.keyLoadFailed("私钥已加密（\(cipherName)），需要提供口令")
        }
        var options = BinaryReader(kdfOptions)
        guard let salt = options.readString(), let rounds = options.readUInt32(), rounds >= 1 else {
            throw SSHError.keyLoadFailed("bcrypt 私钥 KDF 参数无效")
        }
        // 防御异常 rounds 造成的长时间 CPU 消耗；正常 ssh-keygen 默认仅 16 轮。
        guard rounds <= maxBcryptRounds else {
            throw SSHError.keyLoadFailed("bcrypt 私钥 rounds 过大（\(rounds)）")
        }
        // cipher 名决定 KDF 输出长度（key + 16 字节 iv）与 AES 模式；口令只用于内存中的 bcrypt 派生。
        // AEAD cipher 的 16 字节 tag 位于 encrypted 字符串之后，不属于 length 前缀；需显式读取并附到密文末尾。
        var payloadCiphertext = privateBlock
        if cipher.usesGCM {
            guard let tag = reader.readBytes(count: 16) else {
                throw SSHError.keyLoadFailed("AES-GCM 私钥缺少认证 tag")
            }
            payloadCiphertext.append(contentsOf: tag)
        }
        let decrypted = try OpenSSHBcrypt.decryptPrivateKeyBlock(
            ciphertext: payloadCiphertext, passphrase: passphrase, salt: salt, rounds: Int(rounds), cipher: cipher)
        return try parsePrivateBlock(decrypted, wasEncrypted: true)
    }

    private static let maxBcryptRounds: UInt32 = 1_000_000

    private static func parsePrivateBlock(_ block: Data, wasEncrypted: Bool) throws -> ParsedKey {
        var r = BinaryReader(block)
        guard let check1 = r.readUInt32(), let check2 = r.readUInt32(), check1 == check2 else {
            if wasEncrypted {
                throw SSHError.keyLoadFailed("私钥口令错误：bcrypt 解密校验失败（口令不正确或私钥已损坏）")
            }
            throw SSHError.keyLoadFailed("私钥校验失败（数据损坏）")
        }
        guard let keyTypeBytes = r.readString() else { throw SSHError.keyLoadFailed("缺少密钥类型") }
        let keyType = String(decoding: keyTypeBytes, as: UTF8.self)

        switch keyType {
        case "ssh-ed25519":
            guard let pub = r.readString(), let priv = r.readString(), let comment = r.readString() else {
                throw SSHError.keyLoadFailed("ed25519 私钥字段不完整")
            }
            _ = pub; _ = comment
            // OpenSSH 私钥段是 64 字节：32 字节 seed + 32 字节公钥。
            let seed = priv.prefix(32)
            guard seed.count == 32 else { throw SSHError.keyLoadFailed("ed25519 私钥长度无效") }
            let key: Curve25519.Signing.PrivateKey
            do {
                key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
                return ParsedKey(algorithm: .ed25519, privateKey: NIOSSHPrivateKey(ed25519Key: key))
            } catch {
                throw SSHError.keyLoadFailed("ed25519 私钥构造失败: \(error)")
            }

        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard let curveName = r.readString(),
                  let publicPoint = r.readString(),
                  let privateScalar = r.readString(),
                  let comment = r.readString() else {
                throw SSHError.keyLoadFailed("ECDSA 私钥字段不完整")
            }
            _ = curveName; _ = comment
            let key = try makeECDSAPrivateKey(keyType: keyType, publicPoint: publicPoint, privateScalar: privateScalar)
            let algorithm: KeyAlgorithm
            switch keyType {
            case "ecdsa-sha2-nistp256": algorithm = .ecdsaP256
            case "ecdsa-sha2-nistp384": algorithm = .ecdsaP384
            default: algorithm = .ecdsaP521
            }
            return ParsedKey(algorithm: algorithm, privateKey: key)

        case "ssh-rsa":
            let rsa = try SSHRSAPrivateKey.parseOpenSSH(privateFields: r.readRemaining())
            return ParsedKey(algorithm: .rsa, rsaKey: rsa)

        default:
            throw SSHError.unsupported("暂不支持该私钥算法: \(keyType)")
        }
    }

    private static func makeECDSAPrivateKey(keyType: String, publicPoint: Data, privateScalar: Data) throws -> NIOSSHPrivateKey {
        // 私钥标量是 SSH mpint：最高位为 1 时会多一个前导 0x00（P-256 变 33 字节），
        // CryptoKit 只接受恰好为曲线字节长度的标量，需先去掉 mpint 符号位再左补零。
        let scalarLength: Int
        switch keyType {
        case "ecdsa-sha2-nistp256": scalarLength = 32
        case "ecdsa-sha2-nistp384": scalarLength = 48
        case "ecdsa-sha2-nistp521": scalarLength = 66
        default: throw SSHError.unsupported("未知 ECDSA 曲线: \(keyType)")
        }
        var trimmed = privateScalar
        while trimmed.count > scalarLength, trimmed.first == 0 { trimmed.removeFirst() }
        guard trimmed.count <= scalarLength else {
            throw SSHError.keyLoadFailed("ECDSA 私钥标量长度无效")
        }
        let normalized = trimmed.count < scalarLength
            ? Data(repeating: 0, count: scalarLength - trimmed.count) + trimmed
            : trimmed
        _ = publicPoint
        do {
            switch keyType {
            case "ecdsa-sha2-nistp256":
                return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: normalized))
            case "ecdsa-sha2-nistp384":
                return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(rawRepresentation: normalized))
            default:
                return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(rawRepresentation: normalized))
            }
        } catch {
            throw SSHError.keyLoadFailed("ECDSA 私钥构造失败: \(error)")
        }
    }
}

/// 二进制读取器（SSH 线协议大端）。
private struct BinaryReader {
    private let data: Data
    private var offset = 0

    init(_ data: Data) { self.data = data }

    mutating func readBytes(count: Int) -> Data? {
        guard count >= 0, offset + count <= data.count else { return nil }
        let range = offset..<(offset + count)
        offset += count
        return data.subdata(in: range)
    }

    mutating func readUInt32() -> UInt32? {
        guard let bytes = readBytes(count: 4) else { return nil }
        return bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
    }

    mutating func readString() -> Data? {
        guard let length = readUInt32() else { return nil }
        return readBytes(count: Int(length))
    }

    mutating func readRemaining() -> Data {
        defer { offset = data.count }
        return offset < data.count ? data.subdata(in: offset..<data.count) : Data()
    }
}
