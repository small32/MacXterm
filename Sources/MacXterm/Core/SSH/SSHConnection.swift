import Foundation
import CryptoKit
import NIOCore
import NIOPosix
import NIOSSH

/// 主机密钥校验策略。调用方必须显式选择，没有默认的“全部信任”。
public enum HostKeyPolicy: Equatable {
    /// 接受任意主机密钥（仅用于测试/本地环境）。
    case acceptAny
    /// 只接受指定指纹（SHA256 base64 无前缀，如 "SHA256:xxxx"）的主机密钥。
    case pinned(fingerprints: [String])
    /// 交给外部校验闭包决定。
    case custom((NIOSSHPublicKey) -> Bool)

    public static func == (lhs: HostKeyPolicy, rhs: HostKeyPolicy) -> Bool {
        switch (lhs, rhs) {
        case (.acceptAny, .acceptAny): return true
        case (.pinned(let a), .pinned(let b)): return a == b
        case (.custom, .custom): return false
        default: return false
        }
    }
}

/// SSH 连接：负责 TCP 连接、SSH 握手、主机密钥校验与认证。
/// 认证完成后，通过 `makeSessionChannel()` 打开子通道，再用 `SSHSession` 启动远程 shell。
public final class SSHConnection {
    public let config: SSHConfig
    public private(set) var isHandshakeComplete = false

    /// 透传 ssh-agent 签名等待状态供 UI 显示；必须在连接前设置。
    public var onAgentSigningState: ((SSHAgentSignState) -> Void)? {
        didSet { agentSigner?.onStateChange = onAgentSigningState }
    }

    /// 取消尚未完成的 ssh-agent 签名尝试（不影响独立 ssh-agent 或其他连接）。
    public func cancelAgentSigning() {
        agentSigner?.cancelPending()
    }

    private let group: EventLoopGroup
    private var channel: Channel?
    /// 当前 ssh-agent 认证的异步签名器；仅在调用方线程访问，供连接关闭/失败时取消悬挂签名。
    private var agentSigner: SSHAgentSigner?

    /// 测试用：当前连接绑定的 NIO event loop（用于验证签名等待期间事件循环仍可调度任务）。
    var authEventLoopForTesting: EventLoop? { channel?.eventLoop }

    public init(config: SSHConfig) throws {
        guard config.isComplete else {
            throw SSHError.invalidConfig("host/port/user 不完整")
        }
        self.config = config
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    deinit {
        // 未显式 close() 就释放时也不能留下永不完成的签名 promise。
        agentSigner?.cancelPending()
        try? group.syncShutdownGracefully()
    }

    /// 发起连接并完成 SSH 握手与认证（阻塞直到完成或超时）。
    /// 主机密钥策略必须显式传入：本地测试可用 `.acceptAny`，生产应由调用方做 pin 或弹窗确认。
    public func connect(hostKeyPolicy: HostKeyPolicy) throws {
        guard channel == nil else { throw SSHError.connectFailed("连接已存在") }
        SSHConfigOptInState.shared.recordPureSwiftSession()
        let authDelegate = try makeUserAuthDelegate()
        let serverAuthDelegate = HostKeyValidationDelegate(policy: hostKeyPolicy)

        let authPromise = group.next().makePromise(of: Void.self)
        let bootstrap = ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let sync = channel.pipeline.syncOperations
                    let handler = NIOSSHHandler(
                        role: .client(.init(
                            userAuthDelegate: authDelegate,
                            serverAuthDelegate: serverAuthDelegate
                        )),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    try sync.addHandler(handler)
                    // 认证监听必须在 NIOSSHHandler 之后、连接开始协商之前就挂好，避免错过事件。
                    try sync.addHandler(AuthSuccessObserver(promise: authPromise))
                }
            }
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)

        let connected: Channel
        do {
            connected = try bootstrap.connect(host: config.host, port: Int(config.port)).wait()
            self.channel = connected
        } catch {
            authPromise.fail(SSHError.connectFailed("\(error)"))
            throw SSHError.connectFailed("\(error)")
        }

        // 等 SSH 握手与用户认证完成：NIOSSHHandler 成功认证后会触发 UserAuthSuccessEvent。
        switch authPromise.futureResult.waitResult(timeout: config.timeout) {
        case .success:
            isHandshakeComplete = true
        case .failure(let error):
            if case SSHError.timeout = error {
                authPromise.fail(SSHError.timeout)
            }
            // 认证失败/超时：立即失败仍在等待 agent 的签名请求，再关闭连接，二者都不阻塞调用方的事件循环。
            agentSigner?.cancelPending()
            agentSigner = nil
            let closeFuture: EventLoopFuture<Void> = connected.eventLoop.flatSubmit {
                connected.close()
            }
            try? closeFuture.wait()
            self.channel = nil
            throw error
        }
    }

    /// 当前连接是否仍活跃。
    public var isActive: Bool {
        channel?.isActive ?? false
    }

    /// 关闭连接。
    public func close() {
        // 先取消待完成的 ssh-agent 签名：认证尚未完成时调用 close() 也必须让等待方立即失败。
        agentSigner?.cancelPending()
        agentSigner = nil
        if let channel {
            let future: EventLoopFuture<Void> = channel.eventLoop.flatSubmit {
                channel.close()
            }
            try? future.wait()
        }
        channel = nil
        isHandshakeComplete = false
        SSHConfigOptInState.shared.clearPureSwiftIfCurrent()
    }

    /// 在当前连接上创建 SSH session 子通道（认证完成后调用）。
    func makeSessionChannel() throws -> Channel {
        guard let channel, channel.isActive else { throw SSHError.notConnected }
        // NIOSSHHandler 必须在其 channel 的 event loop 上取用与操作。
        let future: EventLoopFuture<Channel> = channel.eventLoop.flatSubmit {
            channel.pipeline.handler(type: NIOSSHHandler.self).flatMap { handler in
                let promise = channel.eventLoop.makePromise(of: Channel.self)
                handler.createChannel(promise, channelType: .session) { child, channelType in
                    guard case .session = channelType else {
                        return child.eventLoop.makeFailedFuture(SSHError.channelFailed("非 session 通道"))
                    }
                    return child.eventLoop.makeSucceededFuture(())
                }
                return promise.futureResult
            }
        }
        do {
            return try future.wait()
        } catch {
            throw SSHError.channelFailed("\(error)")
        }
    }

    // MARK: - 认证

    private func makeUserAuthDelegate() throws -> NIOSSHClientUserAuthenticationDelegate {
        switch config.authMethod {
        case .password(let password):
            return SingleOfferAuthDelegate(config: config, offers: [.password(.init(password: password))])
        case .privateKey(let path, let passphrase):
            let parsed = try OpenSSHKey.parse(path: path, passphrase: passphrase)
            if let key = parsed.privateKey {
                return SingleOfferAuthDelegate(config: config, offers: [.privateKey(.init(privateKey: key))])
            }
            if let rsaKey = parsed.rsaKey {
                return SingleOfferAuthDelegate(config: config, offers: Self.rsaAuthOffers(rsaKey))
            }
            throw SSHError.keyLoadFailed("无法构造私钥签名器")
        case .sshAgent:
            let client = SSHAgentClient()
            guard client.isAvailable else {
                throw SSHError.authenticationFailed("未设置 SSH_AUTH_SOCK，无法使用 ssh-agent 认证")
            }
            let keys = try client.listKeys()
            let signer = SSHAgentSigner(client: client)
            signer.onStateChange = onAgentSigningState
            let offers = Self.agentAuthOffers(signer: signer, keys: keys)
            guard !offers.isEmpty else {
                throw SSHError.authenticationFailed("ssh-agent 中没有可用于公钥认证的密钥")
            }
            self.agentSigner = signer
            return SingleOfferAuthDelegate(config: config, offers: offers)
        case .custom:
            throw SSHError.unsupported("需由调用方提供认证方式（password 或 privateKey）")
        }
    }

    /// RSA 私钥经 vendored NIOSSH 的自定义签名入口接入：公钥 blob 固定为 ssh-rsa 线格式，
    /// userauth 算法名按 rsa-sha2-512 → rsa-sha2-256 → ssh-rsa 依次尝试，签名由 Security 框架完成。
    static func rsaAuthOffers(_ rsaKey: SSHRSAPrivateKey) -> [NIOSSHUserAuthenticationOffer.Offer] {
        ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"].map { algorithm in
            let privateKey = NIOSSHPrivateKey(publicKeyBlob: rsaKey.publicKeyBlob, algorithm: algorithm) { payload in
                try rsaKey.signature(for: payload, algorithm: algorithm)
            }
            return .privateKey(.init(privateKey: privateKey))
        }
    }

    /// ssh-agent 公钥经 vendored NIOSSH 的异步自定义签名入口接入：NIOSSH 提供待签名的 userauth 原始载荷，
    /// agent 按算法对应的 SIGN_REQUEST 标志完成哈希与签名并返回完整 SSH 签名 blob。签名由 `signer`
    /// 在专用后台串行队列执行，通过 EventLoopPromise 异步回传，期间 event loop 保持可调度。
    static func agentAuthOffers(signer: SSHAgentSigner, keys: [SSHAgentClient.AgentKey]) -> [NIOSSHUserAuthenticationOffer.Offer] {
        var offers: [NIOSSHUserAuthenticationOffer.Offer] = []
        for key in keys {
            let algorithms: [String]
            switch key.algorithm {
            case "ssh-rsa":
                algorithms = ["rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"]
            case "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
                algorithms = [key.algorithm]
            default:
                // 证书、FIDO/安全密钥等其他类型暂不接入；保留给其他认证方式处理。
                continue
            }
            for algorithm in algorithms {
                let blob = key.blob
                let privateKey = NIOSSHPrivateKey(publicKeyBlob: blob, algorithm: algorithm) { payload, promise in
                    signer.sign(blob: blob, data: payload, algorithm: algorithm, promise: promise)
                }
                offers.append(.privateKey(.init(privateKey: privateKey)))
            }
        }
        return offers
    }

    static func agentAuthOffers(client: SSHAgentClient, keys: [SSHAgentClient.AgentKey]) -> [NIOSSHUserAuthenticationOffer.Offer] {
        agentAuthOffers(signer: SSHAgentSigner(client: client), keys: keys)
    }
}

/// 依次提供认证凭据的委托：每个 offer 只尝试一次，服务器拒绝后继续下一个候选，
/// 全部用尽（或服务器不支持对应认证方式）则让握手失败。
final class SingleOfferAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private let offers: [NIOSSHUserAuthenticationOffer.Offer]
    private var nextIndex = 0

    init(config: SSHConfig, offers: [NIOSSHUserAuthenticationOffer.Offer]) {
        self.username = config.user
        self.offers = offers
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard nextIndex < offers.count else {
            nextChallengePromise.succeed(nil)
            return
        }
        let offer = offers[nextIndex]
        switch offer {
        case .password:
            guard availableMethods.contains(.password) else {
                nextChallengePromise.fail(SSHError.authenticationFailed("服务器不支持密码认证"))
                return
            }
        case .privateKey:
            guard availableMethods.contains(.publicKey) else {
                nextChallengePromise.fail(SSHError.authenticationFailed("服务器不支持公钥认证"))
                return
            }
        default:
            break
        }
        nextIndex += 1
        nextChallengePromise.succeed(
            NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: offer)
        )
    }
}

/// 主机密钥校验委托。
final class HostKeyValidationDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let policy: HostKeyPolicy

    init(policy: HostKeyPolicy) {
        self.policy = policy
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        switch policy {
        case .acceptAny:
            validationCompletePromise.succeed(())
        case .pinned(let fingerprints):
            let actual = HostKeyFingerprint.sha256(of: hostKey)
            if fingerprints.contains(actual) {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(SSHError.hostKeyRejected)
            }
        case .custom(let validator):
            if validator(hostKey) {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(SSHError.hostKeyRejected)
            }
        }
    }
}

/// 主机密钥指纹（SHA256 base64，无末尾填充，带 "SHA256:" 前缀）。
public enum HostKeyFingerprint {
    public static func sha256(of key: NIOSSHPublicKey) -> String {
        // NIOSSHPublicKey 的线格式可通过导出为 OpenSSH 公钥串再解析其 base64 blob 获得。
        let openSSH = String(openSSHPublicKey: key)
        let parts = openSSH.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else {
            return "SHA256:unknown"
        }
        return fingerprint(blob: blob)
    }

    public static func fingerprint(blob: Data) -> String {
        let digest = Data(SHA256.hash(data: blob))
        let base64 = digest.base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:" + base64
    }
}

/// 监听认证成功事件并完成 promise；连接失败/关闭时也给出失败结果。
final class AuthSuccessObserver: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any

    private let promise: EventLoopPromise<Void>
    private var completed = false

    init(promise: EventLoopPromise<Void>) {
        self.promise = promise
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent, !completed {
            completed = true
            promise.succeed(())
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !completed {
            completed = true
            promise.fail(mapError(error))
        }
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !completed {
            completed = true
            promise.fail(SSHError.authenticationFailed("连接在认证完成前关闭"))
        }
        context.fireChannelInactive()
    }

    private func mapError(_ error: Error) -> Error {
        if let sshError = error as? SSHError { return sshError }
        return SSHError.authenticationFailed("\(error)")
    }
}

extension EventLoopFuture {
    /// 带超时等待结果，超时返回 `.failure(SSHError.timeout)`。
    func waitResult(timeout: TimeInterval) -> Result<Value, Error> {
        let sem = DispatchSemaphore(value: 0)
        var outcome: Result<Value, Error>?
        self.whenComplete { result in
            outcome = result
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            return .failure(SSHError.timeout)
        }
        return outcome ?? .failure(SSHError.timeout)
    }
}
