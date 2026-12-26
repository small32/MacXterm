import Foundation
import Crypto
import NIOSSH

/// OpenSSH 私钥文件解析器：支持 Ed25519、ECDSA P-256/P-384/P-521（含 bcrypt 加密私钥暂不支持的明确报错）。
/// 不打印、不落盘密钥内容；只用于把 `~/.ssh/id_*` 这类文件转成 NIOSSHPrivateKey。
public enum OpenSSHKey {
    public enum KeyAlgorithm: Equatable {
        case ed25519
        case ecdsaP256
        case ecdsaP384
        case ecdsaP521

        public var typeName: String {
            switch self {
            case .ed25519: return "ssh-ed25519"
            case .ecdsaP256: return "ecdsa-sha2-nistp256"
            case .ecdsaP384: return "ecdsa-sha2-nistp384"
            case .ecdsaP521: return "ecdsa-sha2-nistp521"
            }
        }
    }

    public struct ParsedKey {
        public let algorithm: KeyAlgorithm
        public let privateKey: NIOSSHPrivateKey
    }

    /// 从私钥文件路径加载。
    public static func load(path: String, passphrase: String? = nil) throws -> NIOSSHPrivateKey {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw SSHError.keyLoadFailed("无法读取私钥文件: \(path)")
        }
        return try load(data: data, passphrase: passphrase)
    }

    /// 从 OpenSSH 私钥文本加载。
    public static func load(text: String, passphrase: String? = nil) throws -> NIOSSHPrivateKey {
        guard let data = text.data(using: .utf8) else {
            throw SSHError.keyLoadFailed("私钥文本编码无效")
        }
        return try load(data: data, passphrase: passphrase)
    }

    /// 从 PEM 字节加载。
    public static func load(data: Data, passphrase: String? = nil) throws -> NIOSSHPrivateKey {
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

    private static func parse(payload: Data, passphrase: String?) throws -> NIOSSHPrivateKey {
        var reader = BinaryReader(Data(payload))
        guard let magicBytes = reader.readBytes(count: magic.utf8.count),
              String(decoding: magicBytes, as: UTF8.self) == magic else {
            throw SSHError.keyLoadFailed("不是 openssh-key-v1 格式")
        }
        guard let cipher = reader.readString(),
              let kdf = reader.readString(),
              let _ = reader.readString() else { throw SSHError.keyLoadFailed("头部截断") }
        let cipherName = String(decoding: cipher, as: UTF8.self)
        let kdfName = String(decoding: kdf, as: UTF8.self)

        guard let nkeys = reader.readUInt32() else { throw SSHError.keyLoadFailed("缺少密钥数量") }
        guard nkeys == 1 else { throw SSHError.unsupported("仅支持单密钥文件") }
        guard let _ = reader.readString() else { throw SSHError.keyLoadFailed("缺少公钥段") }
        guard let privateBlock = reader.readString() else { throw SSHError.keyLoadFailed("缺少私钥段") }

        guard cipherName == "none" else {
            if kdfName == "bcrypt" {
                throw SSHError.keyLoadFailed("加密私钥（bcrypt）暂不支持解密")
            }
            throw SSHError.keyLoadFailed("不支持的私钥加密方式: \(cipherName)")
        }

        return try parsePrivateBlock(privateBlock)
    }

    private static func parsePrivateBlock(_ block: Data) throws -> NIOSSHPrivateKey {
        var r = BinaryReader(block)
        guard let check1 = r.readUInt32(), let check2 = r.readUInt32(), check1 == check2 else {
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
                return NIOSSHPrivateKey(ed25519Key: key)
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
            return try makeECDSAPrivateKey(keyType: keyType, publicPoint: publicPoint, privateScalar: privateScalar)

        default:
            throw SSHError.unsupported("暂不支持该私钥算法: \(keyType)")
        }
    }

    private static func makeECDSAPrivateKey(keyType: String, publicPoint: Data, privateScalar: Data) throws -> NIOSSHPrivateKey {
        // 私钥标量是大端整数，需要左补零到曲线字节长度。
        let scalarLength: Int
        switch keyType {
        case "ecdsa-sha2-nistp256": scalarLength = 32
        case "ecdsa-sha2-nistp384": scalarLength = 48
        case "ecdsa-sha2-nistp521": scalarLength = 66
        default: throw SSHError.unsupported("未知 ECDSA 曲线: \(keyType)")
        }
        let normalized = privateScalar.count < scalarLength
            ? Data(repeating: 0, count: scalarLength - privateScalar.count) + privateScalar
            : privateScalar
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
}
