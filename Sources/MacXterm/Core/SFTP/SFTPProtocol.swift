import Foundation

/// SFTP v3 协议（draft-ietf-secsh-filexfer-02）包类型与状态码。
/// 帧格式：uint32 length + byte type + payload（length 不含自身 4 字节）。
public enum SFTPPacketType: UInt8, Sendable {
    // 客户端 → 服务端
    case `init` = 1
    case open = 3
    case close = 4
    case read = 5
    case write = 6
    case lstat = 7
    case fstat = 8
    case setstat = 9
    case fsetstat = 10
    case opendir = 11
    case readdir = 12
    case remove = 13
    case mkdir = 14
    case rmdir = 15
    case realpath = 16
    case stat = 17
    case rename = 18
    case readlink = 19
    case symlink = 20
    case extended = 200
    // 服务端 → 客户端
    case version = 2
    case status = 101
    case handle = 102
    case data = 103
    case name = 104
    case attrs = 105
}

/// SFTP v3 状态码。
public enum SFTPStatus: UInt32, Equatable, Sendable {
    case ok = 0
    case eof = 1
    case noSuchFile = 2
    case permissionDenied = 3
    case failure = 4
    case badMessage = 5
    case noConnection = 6
    case connectionLost = 7
    case opUnsupported = 8

    /// 中文描述。
    public var desc: String {
        switch self {
        case .ok: return "OK"
        case .eof: return "EOF"
        case .noSuchFile: return "文件不存在"
        case .permissionDenied: return "权限不足"
        case .failure: return "失败"
        case .badMessage: return "报文错误"
        case .noConnection: return "未连接"
        case .connectionLost: return "连接丢失"
        case .opUnsupported: return "操作不支持"
        }
    }
}

/// SSH_FXF_* open 标志。
public struct SFTPOpenFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let read = SFTPOpenFlags(rawValue: 0x00000001)
    public static let write = SFTPOpenFlags(rawValue: 0x00000002)
    public static let append = SFTPOpenFlags(rawValue: 0x00000004)
    public static let creat = SFTPOpenFlags(rawValue: 0x00000008)
    public static let trunc = SFTPOpenFlags(rawValue: 0x00000010)
    public static let excl = SFTPOpenFlags(rawValue: 0x00000020)
}

/// SSH_FILEXFER_ATTR_* 属性标志。
public struct SFTPAttrFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let size = SFTPAttrFlags(rawValue: 0x00000001)
    public static let uidgid = SFTPAttrFlags(rawValue: 0x00000002)
    public static let permissions = SFTPAttrFlags(rawValue: 0x00000004)
    public static let acmodtime = SFTPAttrFlags(rawValue: 0x00000008)
}

/// 文件属性（ATTRS）。
public struct SFTPFileAttributes: Equatable, Sendable {
    public var flags: SFTPAttrFlags = []
    public var size: UInt64 = 0
    public var uid: UInt32 = 0
    public var gid: UInt32 = 0
    public var permissions: UInt32 = 0
    public var atime: UInt32 = 0
    public var mtime: UInt32 = 0

    public init(flags: SFTPAttrFlags = [], size: UInt64 = 0) {
        self.flags = flags
        self.size = size
    }

    public var isDirectory: Bool { (permissions & 0xF000) == 0x4000 }
    public var isSymbolicLink: Bool { (permissions & 0xF000) == 0xA000 }
    public var isRegularFile: Bool { (permissions & 0xF000) == 0x8000 }
    public var modified: Date? {
        flags.contains(.acmodtime) ? Date(timeIntervalSince1970: TimeInterval(mtime)) : nil
    }
}

/// 一个 SFTP 目录条目（NAME 包中的一项）。
public struct SFTPNameEntry: Equatable, Sendable {
    public var filename: String
    public var longname: String
    public var attributes: SFTPFileAttributes
}

/// SFTP 线上帧编解码。
public enum SFTPWire {
    /// 帧类型 + 载荷。
    public struct Frame: Equatable {
        public var type: SFTPPacketType
        public var payload: Data
    }

    public static func uint32(_ v: UInt32) -> Data {
        var be = v.bigEndian
        return Data(bytes: &be, count: 4)
    }

    public static func uint64(_ v: UInt64) -> Data {
        var be = v.bigEndian
        return Data(bytes: &be, count: 8)
    }

    public static func string(_ s: String) -> Data {
        let bytes = Data(s.utf8)
        return uint32(UInt32(bytes.count)) + bytes
    }

    public static func bytes(_ b: Data) -> Data {
        uint32(UInt32(b.count)) + b
    }

    /// 把类型+载荷包装成线上帧（含长度前缀）。
    public static func encodeFrame(_ type: SFTPPacketType, _ payload: Data) -> Data {
        let body = Data([type.rawValue]) + payload
        return uint32(UInt32(body.count)) + body
    }

    /// 把响应帧包装成线上帧。
    public static func encodeResponseFrame(_ type: SFTPPacketType, _ payload: Data) -> Data {
        encodeFrame(type, payload)
    }

    /// 从缓冲区尝试解析一帧；返回帧与消耗的字节数。
    public static func decodeFrame(from data: Data) -> (frame: Frame, consumed: Int)? {
        guard data.count >= 4 else { return nil }
        let length = data.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        let total = 4 + Int(length)
        guard length >= 1, data.count >= total else { return nil }
        let typeByte = data[data.startIndex + 4]
        guard let type = SFTPPacketType(rawValue: typeByte) else {
            return nil
        }
        let payloadStart = data.index(data.startIndex, offsetBy: 5)
        let payloadEnd = data.index(data.startIndex, offsetBy: total)
        return (Frame(type: type, payload: data[payloadStart..<payloadEnd]), total)
    }

    // MARK: - 请求编码

    public static func encodeInit(version: UInt32 = 3) -> Data {
        encodeFrame(SFTPPacketType.`init`, uint32(version))
    }

    public static func encodeOpen(id: UInt32, path: String, flags: SFTPOpenFlags) -> Data {
        encodeFrame(.open, uint32(id) + string(path) + uint32(flags.rawValue) + uint32(0))
    }

    public static func encodeClose(id: UInt32, handle: Data) -> Data {
        encodeFrame(.close, uint32(id) + bytes(handle))
    }

    public static func encodeRead(id: UInt32, handle: Data, offset: UInt64, length: UInt32) -> Data {
        encodeFrame(.read, uint32(id) + bytes(handle) + uint64(offset) + uint32(length))
    }

    public static func encodeWrite(id: UInt32, handle: Data, offset: UInt64, data: Data) -> Data {
        encodeFrame(.write, uint32(id) + bytes(handle) + uint64(offset) + bytes(data))
    }

    public static func encodeOpenDir(id: UInt32, path: String) -> Data {
        encodeFrame(.opendir, uint32(id) + string(path))
    }

    public static func encodeReadDir(id: UInt32, handle: Data) -> Data {
        encodeFrame(.readdir, uint32(id) + bytes(handle))
    }

    public static func encodeRemove(id: UInt32, path: String) -> Data {
        encodeFrame(.remove, uint32(id) + string(path))
    }

    public static func encodeMkDir(id: UInt32, path: String) -> Data {
        encodeFrame(.mkdir, uint32(id) + string(path) + uint32(0))
    }

    public static func encodeRmDir(id: UInt32, path: String) -> Data {
        encodeFrame(.rmdir, uint32(id) + string(path))
    }

    public static func encodeRename(id: UInt32, from: String, to: String) -> Data {
        encodeFrame(.rename, uint32(id) + string(from) + string(to))
    }

    /// OpenSSH posix-rename@openssh.com：原子覆盖已存在的目标文件。
    public static func encodePosixRename(id: UInt32, from: String, to: String) -> Data {
        encodeFrame(.extended, uint32(id) + string("posix-rename@openssh.com") + string(from) + string(to))
    }

    public static func encodeLStat(id: UInt32, path: String) -> Data {
        encodeFrame(.lstat, uint32(id) + string(path))
    }

    public static func encodeStat(id: UInt32, path: String) -> Data {
        encodeFrame(.stat, uint32(id) + string(path))
    }
}

/// 二进制读取器（大端）。
public struct SFTPReader {
    private let data: Data
    private var offset: Int

    public init(_ data: Data) {
        self.data = data
        self.offset = 0
    }

    public var isAtEnd: Bool { offset >= data.count }

    public mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= data.count else { throw SFTPDecodeError.truncated }
        let v = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.bigEndian
        offset += 4
        return v
    }

    public mutating func readUInt64() throws -> UInt64 {
        guard offset + 8 <= data.count else { throw SFTPDecodeError.truncated }
        let v = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }.bigEndian
        offset += 8
        return v
    }

    public mutating func readStringBytes() throws -> Data {
        let len = Int(try readUInt32())
        guard len >= 0, offset + len <= data.count else { throw SFTPDecodeError.truncated }
        let start = data.index(data.startIndex, offsetBy: offset)
        let end = data.index(start, offsetBy: len)
        offset += len
        return data[start..<end]
    }

    public mutating func readString() throws -> String {
        let bytes = try readStringBytes()
        guard let s = String(data: bytes, encoding: .utf8) else { throw SFTPDecodeError.invalidUTF8 }
        return s
    }

    /// 读取 ATTRS 结构。
    public mutating func readAttributes() throws -> SFTPFileAttributes {
        var attrs = SFTPFileAttributes()
        let raw = try readUInt32()
        attrs.flags = SFTPAttrFlags(rawValue: raw)
        if attrs.flags.contains(.size) { attrs.size = try readUInt64() }
        if attrs.flags.contains(.uidgid) { attrs.uid = try readUInt32(); attrs.gid = try readUInt32() }
        if attrs.flags.contains(.permissions) { attrs.permissions = try readUInt32() }
        if attrs.flags.contains(.acmodtime) { attrs.atime = try readUInt32(); attrs.mtime = try readUInt32() }
        if attrs.flags.rawValue & 0x80000000 != 0 {
            let count = try readUInt32()
            for _ in 0..<count { _ = try readString(); _ = try readString() }
        }
        return attrs
    }
}

public enum SFTPDecodeError: Error, Equatable {
    case truncated
    case invalidUTF8
    case unexpectedType(UInt8)
}

/// SFTP 响应包（按类型解析后的结构）。
public enum SFTPResponse: Equatable, Sendable {
    case version(version: UInt32, extensions: [(String, String)])
    case status(id: UInt32, code: SFTPStatus, message: String)
    case handle(id: UInt32, handle: Data)
    case data(id: UInt32, data: Data)
    case name(id: UInt32, entries: [SFTPNameEntry])
    case attrs(id: UInt32, attributes: SFTPFileAttributes)

    public static func == (lhs: SFTPResponse, rhs: SFTPResponse) -> Bool {
        switch (lhs, rhs) {
        case (.version(let a, let ae), .version(let b, let be)):
            return a == b && ae.count == be.count && zip(ae, be).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case (.status(let id1, let c1, let m1), .status(let id2, let c2, let m2)):
            return id1 == id2 && c1 == c2 && m1 == m2
        case (.handle(let i1, let h1), .handle(let i2, let h2)):
            return i1 == i2 && h1 == h2
        case (.data(let i1, let d1), .data(let i2, let d2)):
            return i1 == i2 && d1 == d2
        case (.name(let i1, let e1), .name(let i2, let e2)):
            return i1 == i2 && e1 == e2
        case (.attrs(let i1, let a1), .attrs(let i2, let a2)):
            return i1 == i2 && a1 == a2
        default:
            return false
        }
    }
}

extension SFTPResponse {
    /// 从线上帧解析响应。无法识别时抛 SFTPDecodeError。
    public static func decode(_ frame: SFTPWire.Frame) throws -> SFTPResponse {
        var r = SFTPReader(frame.payload)
        switch frame.type {
        case .version:
            let version = try r.readUInt32()
            var extensions: [(String, String)] = []
            while !r.isAtEnd, let name = try? r.readString(), let value = try? r.readString() {
                extensions.append((name, value))
            }
            return .version(version: version, extensions: extensions)
        case .status:
            let id = try r.readUInt32()
            let codeRaw = try r.readUInt32()
            let code = SFTPStatus(rawValue: codeRaw) ?? .failure
            let message = (try? r.readString()) ?? ""
            return .status(id: id, code: code, message: message)
        case .handle:
            let id = try r.readUInt32()
            let handle = try r.readStringBytes()
            return .handle(id: id, handle: handle)
        case .data:
            let id = try r.readUInt32()
            let data = try r.readStringBytes()
            return .data(id: id, data: data)
        case .name:
            let id = try r.readUInt32()
            let count = try r.readUInt32()
            var entries: [SFTPNameEntry] = []
            for _ in 0..<count {
                let filename = try r.readString()
                let longname = try r.readString()
                let attrs = try r.readAttributes()
                entries.append(SFTPNameEntry(filename: filename, longname: longname, attributes: attrs))
            }
            return .name(id: id, entries: entries)
        case .attrs:
            let id = try r.readUInt32()
            let attrs = try r.readAttributes()
            return .attrs(id: id, attributes: attrs)
        default:
            throw SFTPDecodeError.unexpectedType(frame.type.rawValue)
        }
    }
}

/// 把属性结构编码为 ATTRS（当前只需空属性）。
public enum SFTPAttrEncoder {
    public static func encode(_ attrs: SFTPFileAttributes = .init()) -> Data {
        var out = SFTPWire.uint32(attrs.flags.rawValue)
        if attrs.flags.contains(.size) { out += SFTPWire.uint64(attrs.size) }
        if attrs.flags.contains(.uidgid) { out += SFTPWire.uint32(attrs.uid); out += SFTPWire.uint32(attrs.gid) }
        if attrs.flags.contains(.permissions) { out += SFTPWire.uint32(attrs.permissions) }
        if attrs.flags.contains(.acmodtime) { out += SFTPWire.uint32(attrs.atime); out += SFTPWire.uint32(attrs.mtime) }
        return out
    }
}
