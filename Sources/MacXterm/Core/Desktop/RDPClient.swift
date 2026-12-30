import Crypto
import Darwin
import Foundation
import Network
import Security

public enum RDPError: Error, Equatable {
    case missingClient, invalidHost, invalidUsername, invalidPassword, inputFailed
    case certificateRejected, certificateProbeFailed
}

/// 传给 FreeRDP 的证书策略；默认严格拒绝未登记证书。
/// fingerprint 绑定用户已接受的证书指纹：FreeRDP 仍严格校验，仅放行该指纹。
enum RDPCertificatePolicy {
    case deny
    case fingerprint(String)
}

/// 探测结果：拿到证书信息，或探测失败。
enum RDPCertificateProbeResult {
    case probed(RDPCertificateInfo)
    case failed
}

/// 保证探测 continuation 只被恢复一次（状态回调与超时可能并发触发）。
private final class RDPCertificateResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private let continuation: CheckedContinuation<RDPCertificateProbeResult, any Error>

    init(_ continuation: CheckedContinuation<RDPCertificateProbeResult, any Error>) {
        self.continuation = continuation
    }

    func resume(_ result: RDPCertificateProbeResult) {
        lock.lock()
        guard !resumed else { lock.unlock(); return }
        resumed = true
        lock.unlock()
        continuation.resume(returning: result)
    }
}

/// 探测过程中从 TLS verify block 捕获的值（verify block 在后台队列执行）。
private final class RDPCertificateProbeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (der: Data, commonName: String?, chainOK: Bool, hostOK: Bool)?
    func set(_ value: (der: Data, commonName: String?, chainOK: Bool, hostOK: Bool)) {
        lock.lock(); stored = value; lock.unlock()
    }
    var value: (der: Data, commonName: String?, chainOK: Bool, hostOK: Bool)? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}

/// A running FreeRDP process is not proof of a successful server login.
public final class RDPClient {
    private let process: Process

    public var isRunning: Bool { process.isRunning }
    public var exitStatus: Int32? { isRunning ? nil : process.terminationStatus }

    public static func installedClient() -> URL? {
        if let bundled = bundledClient(in: Bundle.main.bundleURL) { return bundled }
        for bin in ["/opt/homebrew/bin", "/usr/local/bin"] {
            for name in ["sdl-freerdp3", "sdl-freerdp", "xfreerdp3", "xfreerdp"] {
                let url = URL(fileURLWithPath: bin).appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: url.path) { return url }
            }
        }
        return nil
    }

    static func bundledClient(in appURL: URL) -> URL? {
        for root in [appURL.appendingPathComponent("Contents/Resources/FreeRDP/bin"),
                     appURL.appendingPathComponent("Resources/FreeRDP/bin")] {
            for name in ["sdl-freerdp3", "sdl-freerdp", "xfreerdp3", "xfreerdp"] {
                let url = root.appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: url.path) { return url }
            }
        }
        return nil
    }

    static func arguments(for endpoint: DesktopEndpoint) throws -> [String] {
        try arguments(for: endpoint, certificate: .deny)
    }

    static func arguments(for endpoint: DesktopEndpoint, certificate: RDPCertificatePolicy) throws -> [String] {
        guard endpoint.kind == .rdp else { throw DesktopError.unsupportedProtocol }
        let host = endpoint.host
        var ipv6 = in6_addr()
        let address: String
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            address = "[\(host)]"
        } else {
            guard host.utf8.count <= 253, host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
            }) else { throw RDPError.invalidHost }
            address = host
        }
        guard let user = endpoint.username, !user.trimmingCharacters(in: .whitespaces).isEmpty,
              user.rangeOfCharacter(from: .controlCharacters) == nil else { throw RDPError.invalidUsername }
        let certificateArgument: String
        switch certificate {
        case .deny:
            certificateArgument = "/cert:deny"
        case .fingerprint(let fingerprint):
            // FreeRDP 3.x 的 /cert 组合值：deny 打底，fingerprint 仅放行该指纹（单个参数，无冒号小写 hex）。
            let hex = fingerprint.lowercased().filter { $0 != ":" && !$0.isWhitespace }
            certificateArgument = "/cert:deny,fingerprint:sha256:\(hex)"
        }
        return ["/v:\(address):\(endpoint.port)", "/u:\(user)", "/sec:nla",
                certificateArgument, "/from-stdin:force"]
    }

    public init(endpoint: DesktopEndpoint, executable: URL? = RDPClient.installedClient(),
                password: () throws -> String) throws {
        let arguments = try Self.arguments(for: endpoint)
        process = try Self.spawn(executable: executable, arguments: arguments, password: password)
    }

    /// 交互连接先确定策略，再读取密码；已记住的例外仍探测核对指纹，指纹命中不再提示。
    public convenience init(endpoint: DesktopEndpoint, executable: URL? = RDPClient.installedClient(),
                certificatePrompt: RDPCertificatePrompt?, exceptions: RDPCertificateExceptions? = nil,
                password: () throws -> String) async throws {
        try await self.init(endpoint: endpoint, executable: executable, certificatePrompt: certificatePrompt,
                            exceptions: exceptions, trustedRootDER: nil, password: password)
    }

    /// 内部入口：trustedRootDER 仅供测试以指定信任锚验证受信分支。
    init(endpoint: DesktopEndpoint, executable: URL? = RDPClient.installedClient(),
         certificatePrompt: RDPCertificatePrompt?, exceptions: RDPCertificateExceptions? = nil,
         trustedRootDER: Data?, password: () throws -> String) async throws {
        // 先本地校验主机/用户名，再做任何网络探测。
        _ = try Self.arguments(for: endpoint)
        guard let executable, executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path),
              try executable.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw RDPError.missingClient }
        try Task.checkCancellation()
        var policy: RDPCertificatePolicy = .deny
        // 提供 prompt 时隐含启用默认例外存储，确保用户选择跳过后按主机+端口记住。
        let exceptions = exceptions ?? (certificatePrompt == nil ? nil : RDPCertificateExceptions())
        if let exceptions, exceptions.isSkipped(host: endpoint.host, port: endpoint.port) {
            // 例外绑定证书指纹：仍先匿名探测当前证书，防止服务器换证书后静默沿用旧例外。
            // 探测失败必须停止连接，不得按旧例外离线回退；受信证书走严格校验。
            // 例外文件写盘失败或用户拒绝必须照常抛出，不能绕过证书校验。
            let info = try await Self.probeCertificate(host: endpoint.host, port: endpoint.port,
                                                        anchorDER: trustedRootDER)
            if info.trusted {
                policy = .deny
            } else if exceptions.matches(host: endpoint.host, port: endpoint.port,
                                         fingerprint: info.sha256Fingerprint) {
                policy = .fingerprint(info.sha256Fingerprint)
            } else {
                try exceptions.reset(host: endpoint.host, port: endpoint.port)
                guard let certificatePrompt else { throw RDPError.certificateRejected }
                guard await certificatePrompt(info) else { throw RDPError.certificateRejected }
                try Task.checkCancellation()
                try exceptions.skip(host: endpoint.host, port: endpoint.port,
                                    fingerprint: info.sha256Fingerprint)
                policy = .fingerprint(info.sha256Fingerprint)
            }
        } else if let certificatePrompt {
            let info = try await Self.probeCertificate(host: endpoint.host, port: endpoint.port,
                                                       anchorDER: trustedRootDER)
            if !info.trusted {
                guard await certificatePrompt(info) else { throw RDPError.certificateRejected }
                try Task.checkCancellation()
                try exceptions?.skip(host: endpoint.host, port: endpoint.port,
                                     fingerprint: info.sha256Fingerprint)
                policy = .fingerprint(info.sha256Fingerprint)
            }
        }
        try Task.checkCancellation()
        process = try Self.spawn(executable: executable,
                                 arguments: try Self.arguments(for: endpoint, certificate: policy),
                                 password: password)
    }

    /// 仅执行 X.224 协商与 TLS 握手，不发送用户名或 CredSSP 凭据。
    static func probeCertificate(host: String, port: UInt16, anchorDER: Data? = nil) async throws -> RDPCertificateInfo {
        let box = RDPCertificateProbeBox()
        let tls = NWProtocolTLS.Options()
        let basicPolicy = SecPolicyCreateBasicX509()
        let hostPolicy = SecPolicyCreateSSL(true, host as CFString)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, serverTrust, complete in
            let trust = sec_trust_copy_ref(serverTrust).takeRetainedValue()
            if let anchorDER, let anchor = SecCertificateCreateWithData(nil, anchorDER as CFData),
               SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess {
                SecTrustSetAnchorCertificatesOnly(trust, true)
            }
            SecTrustSetPolicies(trust, [basicPolicy] as CFArray)
            let chainOK = SecTrustEvaluateWithError(trust, nil)
            var hostOK = false
            if chainOK {
                SecTrustSetPolicies(trust, [hostPolicy] as CFArray)
                hostOK = SecTrustEvaluateWithError(trust, nil)
            }
            // SecTrustCopyCertificateChain 返回 CFArray；经 NSArray 桥接取叶子证书，保持 ARC 平衡。
            if let chain = SecTrustCopyCertificateChain(trust),
               let certs = (chain as NSArray) as? [SecCertificate], let leaf = certs.first {
                var der: CFData?
                if SecItemExport(leaf, SecExternalFormat.formatX509Cert, [], nil, &der) == errSecSuccess,
                   let der {
                    var commonName: CFString?
                    let name = SecCertificateCopyCommonName(leaf, &commonName) == errSecSuccess
                        ? commonName as String? : nil
                    box.set((der: Data(der as Data), commonName: name, chainOK: chainOK, hostOK: hostOK))
                }
            }
            // 握手本身总是放行；信任判断交给调用方，探测不发送凭据。
            complete(true)
        }, DispatchQueue(label: "MacXterm.RDP.Trust"))
        let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
                                      using: RDPNegotiation.parameters(tls: tls))
        let timeout = DispatchWorkItem { connection.cancel() }
        defer {
            timeout.cancel()
            connection.cancel()
        }
        let outcome = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = RDPCertificateResumeOnce(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        guard let captured = box.value else { return once.resume(.failed) }
                        once.resume(.probed(Self.certificateInfo(host: host, port: port, captured: captured)))
                    case .waiting, .failed, .cancelled:
                        once.resume(.failed)
                    default:
                        break
                    }
                }
                connection.start(queue: DispatchQueue(label: "MacXterm.RDP.Probe"))
                DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
            }
        } onCancel: {
            connection.cancel()
        }
        try Task.checkCancellation()
        guard case .probed(let info) = outcome else { throw RDPError.certificateProbeFailed }
        return info
    }

    private static func certificateInfo(host: String, port: UInt16,
                                        captured: (der: Data, commonName: String?, chainOK: Bool, hostOK: Bool)) -> RDPCertificateInfo {
        let digest = SHA256.hash(data: captured.der)
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined(separator: ":")
        let trusted = captured.chainOK && captured.hostOK
        let reason: String?
        if trusted {
            reason = nil
        } else if !captured.chainOK {
            reason = "证书链未受系统信任"
        } else {
            reason = "主机名与证书不匹配"
        }
        return RDPCertificateInfo(
            host: host, port: port, commonName: captured.commonName,
            sha256Fingerprint: fingerprint, trusted: trusted, failureReason: reason)
    }

    private static func spawn(executable: URL?, arguments: [String],
                              password: () throws -> String) throws -> Process {
        guard let executable, executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path),
              try executable.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw RDPError.missingClient }
        let value = try password()
        guard !value.isEmpty, value.utf8.count < 512, value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw RDPError.invalidPassword
        }
        let input = Pipe()
        // A single bounded line fits in the empty pipe before spawn, even if exec fails.
        do {
            try input.fileHandleForWriting.write(contentsOf: Data((value + "\n").utf8))
            try input.fileHandleForWriting.close()
        } catch { throw RDPError.inputFailed }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input.fileHandleForReading
        defer { try? input.fileHandleForReading.close() }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "USER", "LANG", "TMPDIR", "DISPLAY", "XAUTHORITY", "PATH"].contains($0.key)
        }
        try process.run()
        return process
    }

    func waitUntilExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [process] in
                process.waitUntilExit()
                continuation.resume()
            }
        }
        return process.terminationStatus
    }

    public func stop() {
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }
}
