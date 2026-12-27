import Foundation
import Darwin

/// SSH_AUTH_SOCK 上的 OpenSSH agent 客户端（Unix domain socket，逐帧 length + payload）。
/// 仅实现列密钥与请求签名；由 SSHConnection 通过 vendored NIOSSH 的自定义签名入口接入公钥认证。
public struct SSHAgentClient: Sendable {
    private let socketPath: String
    private let socketTimeout: TimeInterval

    /// - Parameters:
    ///   - socketPath: agent 的 AF_UNIX 路径；省略时读取 `SSH_AUTH_SOCK`。
    ///   - timeout: 单次 socket 收发超时（秒），默认 5 秒；必须是有限正数，否则回退为 5 秒。
    public init(socketPath: String? = nil, timeout: TimeInterval = 5) {
        self.socketPath = socketPath ?? ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? ""
        self.socketTimeout = timeout.isFinite && timeout > 0 ? timeout : 5
    }

    public var isAvailable: Bool { !socketPath.isEmpty }

    public struct AgentKey: Sendable {
        public let algorithm: String
        public let blob: Data
        public let comment: String
    }

    /// 列取 agent 中的公钥（SSH_AGENTC_REQUEST_IDENTITIES = 11）。
    public func listKeys() throws -> [AgentKey] {
        guard isAvailable else { throw SSHError.keyLoadFailed("未设置 SSH_AUTH_SOCK") }
        let response = try exchange(Data([11])) // SSH_AGENTC_REQUEST_IDENTITIES
        var reader = SSHReader(response)
        guard reader.readUInt8() == 12 else { throw SSHError.keyLoadFailed("agent 列密钥响应无效") }
        guard let count = reader.readUInt32() else { throw SSHError.keyLoadFailed("agent 密钥数量截断") }
        var keys: [AgentKey] = []
        for _ in 0..<count {
            guard let blob = reader.readString(), let comment = reader.readString() else {
                throw SSHError.keyLoadFailed("agent 密钥条目截断")
            }
            var blobReader = SSHReader(blob)
            guard let typeBytes = blobReader.readString(),
                  let algorithm = String(data: typeBytes, encoding: .utf8) else { continue }
            keys.append(AgentKey(
                algorithm: algorithm,
                blob: blob,
                comment: String(data: comment, encoding: .utf8) ?? ""
            ))
        }
        return keys
    }

    /// 请求 agent 用指定公钥对 data 签名，返回 SSH 签名线格式 `string<alg> string<sig>`。
    /// algorithm 对 RSA 可选 `rsa-sha2-512` / `rsa-sha2-256` / `ssh-rsa`，其他算法传公钥算法名。
    public func sign(data: Data, using key: AgentKey, algorithm: String) throws -> Data {
        try sign(blob: key.blob, data: data, algorithm: algorithm)
    }

    /// 请求 agent 对 data 签名（SSH_AGENTC_SIGN_REQUEST = 13）。
    func sign(blob: Data, data: Data, algorithm: String) throws -> Data {
        guard isAvailable else { throw SSHError.authenticationFailed("未设置 SSH_AUTH_SOCK") }
        var request = Data([13]) // SSH_AGENTC_SIGN_REQUEST
        SSHWire.writeString(blob, to: &request)
        SSHWire.writeString(data, to: &request)
        // SSH_AGENT_RSA_SHA2_256 = 0x02；SSH_AGENT_RSA_SHA2_512 = 0x04；其他算法为 0。
        let flags: UInt32
        switch algorithm {
        case "rsa-sha2-512": flags = 0x04
        case "rsa-sha2-256": flags = 0x02
        default: flags = 0
        }
        SSHWire.writeUInt32(flags, to: &request)
        let response = try exchange(request)
        var reader = SSHReader(response)
        guard reader.readUInt8() == 14 else { throw SSHError.authenticationFailed("agent 签名被拒绝") }
        guard let wrapped = reader.readString() else { throw SSHError.authenticationFailed("agent 签名响应截断") }
        var sigReader = SSHReader(wrapped)
        guard let sigAlgorithm = sigReader.readString(), let sigBytes = sigReader.readString(),
              let actualAlgorithm = String(data: sigAlgorithm, encoding: .utf8) else {
            throw SSHError.authenticationFailed("agent 签名格式无效")
        }
        // 必须与请求算法一致，否则把 rsa-sha2 签名错标成 ssh-rsa 会被服务器拒绝。
        guard actualAlgorithm == algorithm else {
            throw SSHError.authenticationFailed("agent 返回了不匹配的签名算法: \(actualAlgorithm)")
        }
        var out = Data()
        SSHWire.writeString(algorithm, to: &out)
        SSHWire.writeString(sigBytes, to: &out)
        return out
    }

    private func exchange(_ payload: Data) throws -> Data {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SSHError.connectFailed("无法创建 Unix socket") }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // agent 无响应时不能永久阻塞调用方；收发超时为构造时配置（默认 5 秒）。
        let wholeSeconds = Int(socketTimeout)
        let fractionalMicros = Int32(min(999_999, max(0, ((socketTimeout - Double(wholeSeconds)) * 1_000_000).rounded())))
        var timeout = timeval(tv_sec: wholeSeconds, tv_usec: fractionalMicros)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw SSHError.invalidConfig("SSH_AUTH_SOCK 路径过长")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
            ptr[0..<bytes.count].copyBytes(from: bytes)
            ptr[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw SSHError.connectFailed("无法连接 SSH_AUTH_SOCK") }
        var frame = Data()
        SSHWire.writeUInt32(UInt32(payload.count), to: &frame)
        frame.append(payload)
        try frame.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                guard n > 0 else { throw SSHError.connectFailed("agent 写入失败") }
                sent += n
            }
        }
        var header = Data()
        try readExact(fd: fd, count: 4, into: &header)
        let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard length > 0, length <= 1 << 20 else { throw SSHError.connectFailed("agent 响应长度无效") }
        var body = Data()
        try readExact(fd: fd, count: length, into: &body)
        return body
    }

    private func readExact(fd: Int32, count: Int, into data: inout Data) throws {
        var buffer = [UInt8](repeating: 0, count: count)
        var readCount = 0
        while readCount < count {
            let n = buffer.withUnsafeMutableBytes { ptr in
                read(fd, ptr.baseAddress!.advanced(by: readCount), count - readCount)
            }
            guard n > 0 else { throw SSHError.connectFailed("agent 读取失败") }
            readCount += n
        }
        data.append(contentsOf: buffer)
    }
}
