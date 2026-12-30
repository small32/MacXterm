import Foundation
import Darwin

/// 链式取密钥中单跳的白名单解析端点：真实地址、登录用户与该跳显式配置的身份文件。
struct SSHChainHopEndpoint: Equatable, Sendable {
    let host: String
    let port: UInt16
    let user: String
    let identityFile: String?

    init(host: String, port: UInt16, user: String, identityFile: String? = nil) {
        self.host = host
        self.port = port
        self.user = user
        self.identityFile = identityFile
    }
}

/// 单跳取密钥路径：直扫（仅跳板链第一跳），或经已确认前置跳建立的本地端口转发隧道。
enum SSHChainScanRoute: Equatable, Sendable {
    case direct
    case tunnel(destination: SSHChainHopEndpoint, preceding: [SSHChainHopEndpoint])
}

/// 扫描计划中的单跳（纯函数输出，可离线断言）。
struct SSHChainScanStep: Equatable, Sendable {
    let role: SystemSSHSupport.SystemSSHHostKeyHopRole
    /// 1 起的扫描顺序：跳板按链顺序在前，最终目标最后。
    let order: Int
    let endpoint: SSHChainHopEndpoint
    let route: SSHChainScanRoute
}

/// 直扫观察（内部测试接缝）：记录每次 keyscan 的实际拨号目标与路径。
/// `dialHost`/`dialPort` 是 keyscan 真正连接的位置；隧道跳为 127.0.0.1 上的隧道本地端口。
struct SSHHostKeyScanObservation: Equatable, Sendable {
    let role: SystemSSHSupport.SystemSSHHostKeyHopRole
    let order: Int
    let realHost: String
    let realPort: UInt16
    let dialHost: String
    let dialPort: UInt16
    let viaTunnel: Bool
    let tunnelLocalPort: UInt16?
}

/// ProxyJump 链式取密钥：扫描计划、隧道配置生成与隧道子进程生命周期。
/// 铁律：最终目标与第二跳起只经已独立确认的跳板链到达，禁止直连回退、放宽校验或读取用户 SSH 配置。
enum SystemSSHChainScan {
    /// 隧道目的地区块使用的内部别名（与最终会话别名同样避免配置段互相干扰）。
    static let relayConfigAlias = "macxterm-tunnel-relay"

    static func jumpConfigAlias(_ index: Int) -> String { "macxterm-tunnel-jump-\(index)" }

    /// 生成扫描计划：第一跳直扫；其余每跳经前一跳（目的地）与更早各跳（ProxyJump）的隧道到达。
    static func plan(resolved: SSHResolvedTarget?, config: SSHConfig) -> [SSHChainScanStep] {
        let finalHost = resolved?.host ?? config.host
        let finalPort = resolved?.port ?? config.port
        let finalUser = resolved?.user ?? config.user
        guard let resolved, !resolved.jumpChain.isEmpty else {
            return [SSHChainScanStep(role: .finalTarget, order: 1,
                                     endpoint: SSHChainHopEndpoint(host: finalHost, port: finalPort, user: finalUser),
                                     route: .direct)]
        }
        var endpoints: [SSHChainHopEndpoint] = resolved.jumpChain.map { hop in
            SSHChainHopEndpoint(host: hop.host, port: hop.port,
                                user: hop.user ?? finalUser,
                                identityFile: hop.identityFile)
        }
        endpoints.append(SSHChainHopEndpoint(host: finalHost, port: finalPort,
                                             user: finalUser,
                                             identityFile: resolved.identityFile))
        return endpoints.enumerated().map { index, endpoint in
            let isJump = index < resolved.jumpChain.count
            let route: SSHChainScanRoute
            if index == 0 {
                route = .direct
            } else {
                route = .tunnel(destination: endpoints[index - 1],
                                preceding: Array(endpoints[0..<index - 1]))
            }
            return SSHChainScanStep(role: isJump ? .jump : .finalTarget,
                                    order: index + 1,
                                    endpoint: endpoint,
                                    route: route)
        }
    }

    /// -L 转发规格中的目标主机：IPv6 字面量加方括号。
    static func forwardTargetSpec(_ host: String) -> String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }

    /// 生成 0600 临时隧道 `-F` 配置：每跳只用其显式 IdentityFile（未配置则 `none`，禁用默认身份），
    /// agent 未授权时 `IdentityAgent none`；Host * 强制严格主机密钥与临时 known_hosts。
    @discardableResult
    static func makeTunnelConfig(destination: SSHChainHopEndpoint,
                                 preceding: [SSHChainHopEndpoint],
                                 knownHostsURL: URL,
                                 connectTimeoutSeconds: Int,
                                 agentAuthorized: Bool,
                                 directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        guard knownHostsURL.isFileURL,
              !knownHostsURL.path.contains(where: { $0 == "\n" || $0 == "\r" }) else {
            throw SSHConfigWhitelistError.unsafeValue("UserKnownHostsFile")
        }
        try validateEndpoint(destination)
        for endpoint in preceding { try validateEndpoint(endpoint) }
        let dir = directory.appendingPathComponent("MacXtermSSHTunnel-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let file = dir.appendingPathComponent("config")
        var lines: [String] = [
            "Host \(relayConfigAlias)",
            "    HostName \(destination.host)",
            "    Port \(destination.port)",
            "    User \(destination.user)",
            "    IdentityFile \(destination.identityFile ?? "none")",
        ]
        if !preceding.isEmpty {
            let proxyJump = preceding.enumerated().map { jumpConfigAlias($0.offset) }.joined(separator: ",")
            lines.append("    ProxyJump \(proxyJump)")
        }
        for (index, endpoint) in preceding.enumerated() {
            lines.append("")
            lines.append("Host \(jumpConfigAlias(index))")
            lines.append("    HostName \(endpoint.host)")
            lines.append("    Port \(endpoint.port)")
            lines.append("    User \(endpoint.user)")
            lines.append("    IdentityFile \(endpoint.identityFile ?? "none")")
        }
        lines += [
            "",
            "Host *",
            "    StrictHostKeyChecking yes",
            "    UserKnownHostsFile \"\(knownHostsURL.path)\"",
            "    GlobalKnownHostsFile /dev/null",
            "    UpdateHostKeys no",
            "    ExitOnForwardFailure yes",
            "    ConnectTimeout \(connectTimeoutSeconds)",
        ]
        if !agentAuthorized {
            lines.append("    IdentityAgent none")
        }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }

    private static func validateEndpoint(_ endpoint: SSHChainHopEndpoint) throws {
        try SSHConfigWhitelist.validateValue(endpoint.host, keyword: "HostName")
        try SSHConfigWhitelist.validateValue(endpoint.user, keyword: "User")
        if let identity = endpoint.identityFile {
            try SSHConfigWhitelist.validateValue(identity, keyword: "IdentityFile")
        }
        guard endpoint.port > 0 else { throw SSHConfigWhitelistError.invalidPort(String(endpoint.port)) }
    }

    /// 探测一个空闲回环端口（bind 0 后立刻释放）；连续失败时有限重试。
    static func probeFreeLoopbackPort() throws -> UInt16 {
        for _ in 0..<5 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size),
                                   sin_family: sa_family_t(AF_INET),
                                   sin_port: 0,
                                   sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
                                   sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
            let bound = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else {
                let code = errno
                Darwin.close(fd)
                throw SSHError.connectFailed("绑定回环隧道端口失败：\(SystemSSHSupport.posixErrorMessage(code))")
            }
            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let got = withUnsafeMutablePointer(to: &actual) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &length)
                }
            }
            Darwin.close(fd)
            guard got == 0 else { continue }
            let port = UInt16(bigEndian: actual.sin_port)
            if port > 0 { return port }
        }
        throw SSHError.connectFailed("无法分配回环隧道端口")
    }

    /// 解析 lsof 输出：本隧道子进程是否在指定端口监听（NAME 列以 `:<port>` 结尾即命中）。
    static func lsofListensOnPort(text: String, port: UInt16) -> Bool {
        let wanted = ":\(port)"
        for rawLine in text.split(separator: "\n") {
            for rawToken in rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                var token = String(rawToken)
                while let open = token.firstIndex(of: "(") {
                    token = String(token[..<open])
                    if token.isEmpty { break }
                }
                if token.count > wanted.count, token.hasSuffix(wanted) { return true }
            }
        }
        return false
    }
}

/// 单条链式取密钥隧道：经系统 ssh 在已确认前置跳上建立 `127.0.0.1:<本地端口>` 到下一跳的转发。
/// 端口归属经 lsof 确认（监听进程必须是本隧道子进程）后才允许 keyscan 拨号；
/// 超时、端口冲突与调用方清理都会终止子进程并删除临时隧道配置。
final class SystemSSHChainTunnel {
    private enum TunnelFailure: Error {
        case portConflict(diagnostics: String)
        case sshExited(status: Int32, diagnostics: String)
        case attributionTimeout
        case attributionUnavailable(String)
    }

    private static let lsofExecutable = "/usr/sbin/lsof"
    private static let attributionPollInterval: UInt32 = 150_000

    private let config: SSHConfig
    private let step: SSHChainScanStep
    private let destination: SSHChainHopEndpoint
    private let preceding: [SSHChainHopEndpoint]
    private let knownHostsURL: URL
    private let plan: SystemSSHAuthPlan?
    private let agentAuthorized: Bool
    private let connectTimeoutSeconds: Int

    private let lock = NSLock()
    private var process: Process?
    private var tunnelConfigURL: URL?
    private var stderrData = Data()
    private var exitStatusValue: Int32?
    private var didExit = false
    private var tornDown = false

    init(config: SSHConfig,
         step: SSHChainScanStep,
         destination: SSHChainHopEndpoint,
         preceding: [SSHChainHopEndpoint],
         knownHostsURL: URL,
         plan: SystemSSHAuthPlan?,
         agentAuthorized: Bool) {
        self.config = config
        self.step = step
        self.destination = destination
        self.preceding = preceding
        self.knownHostsURL = knownHostsURL
        self.plan = plan
        self.agentAuthorized = agentAuthorized
        self.connectTimeoutSeconds = SystemSSHSupport.keyscanTimeoutSeconds(config.timeout)
    }

    deinit { teardown() }

    /// 建立隧道并返回已确认归属的本地端口；失败时自行清理子进程与临时配置。
    func open() async throws -> UInt16 {
        try await Task.detached(priority: .userInitiated) { [self] in
            try self.openBlocking()
        }.value
    }

    /// 幂等清理：SIGTERM→SIGKILL 终止子进程，删除临时隧道配置目录。
    func teardown() {
        lock.lock()
        guard !tornDown else { lock.unlock(); return }
        tornDown = true
        let proc = process
        let configURL = tunnelConfigURL
        process = nil
        tunnelConfigURL = nil
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
            let softDeadline = Date().addingTimeInterval(0.3)
            while proc.isRunning && Date() < softDeadline { usleep(10_000) }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                let hardDeadline = Date().addingTimeInterval(0.3)
                while proc.isRunning && Date() < hardDeadline { usleep(10_000) }
            }
        }
        if let configURL { SSHConfigWhitelist.removeTemporaryConfig(configURL) }
    }

    // MARK: - 私有流程

    private func openBlocking() throws -> UInt16 {
        for attempt in 0..<3 {
            let port = try SystemSSHChainScan.probeFreeLoopbackPort()
            do {
                try startTunnel(localPort: port)
                try awaitAttribution(localPort: port)
                return port
            } catch let failure as TunnelFailure {
                switch failure {
                case .portConflict:
                    teardownProcessOnly()
                    if attempt < 2 { continue }
                    throw SSHError.connectFailed("回环隧道端口反复冲突，无法建立 ProxyJump 隧道")
                case .sshExited(let status, let diagnostics):
                    teardownProcessOnly()
                    throw SystemSSHSupport.mapSSHExit(exitStatus: status, diagnostics: diagnostics)
                        ?? SSHError.connectFailed("ProxyJump 隧道子进程退出（状态码 \(status)）：\(diagnostics)")
                case .attributionTimeout:
                    teardownProcessOnly()
                    throw SSHError.connectFailed("ProxyJump 隧道建立超时（等待端口归属确认）")
                case .attributionUnavailable(let detail):
                    teardownProcessOnly()
                    throw SSHError.connectFailed("无法确认隧道端口归属：\(detail)；拒绝连接未确认归属的端口")
                }
            } catch {
                teardownProcessOnly()
                throw error
            }
        }
        throw SSHError.connectFailed("回环隧道端口反复冲突，无法建立 ProxyJump 隧道")
    }

    private func startTunnel(localPort: UInt16) throws {
        let tunnelConfig = try SystemSSHChainScan.makeTunnelConfig(
            destination: destination, preceding: preceding,
            knownHostsURL: knownHostsURL,
            connectTimeoutSeconds: connectTimeoutSeconds,
            agentAuthorized: agentAuthorized)
        let environment: [String: String]
        if let plan {
            environment = SystemSSHSupport.makeLaunchEnvironment(config: config, plan: plan)
        } else {
            environment = SystemSSHSupport.makeLaunchEnvironment(config: config, agentSocketAuthorized: false)
        }
        let arguments = [
            "-F", tunnelConfig.path,
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ConnectTimeout=\(connectTimeoutSeconds)",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=\(knownHostsURL.path)",
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "UpdateHostKeys=no",
            "-N",
            "-L", "127.0.0.1:\(localPort):\(SystemSSHChainScan.forwardTargetSpec(step.endpoint.host)):\(step.endpoint.port)",
            "--", SystemSSHChainScan.relayConfigAlias,
        ]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: SystemSSHSupport.sshExecutable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.lock.lock()
            self.didExit = true
            self.exitStatusValue = finished.terminationStatus
            self.lock.unlock()
        }
        // 先登记临时配置再启动：启动抛错时立即清理，避免泄漏隧道配置目录。
        lock.lock()
        self.tunnelConfigURL = tunnelConfig
        lock.unlock()
        do {
            try process.run()
        } catch {
            teardownProcessOnly()
            throw SSHError.connectFailed("无法启动 ProxyJump 隧道：\(error.localizedDescription)")
        }
        lock.lock()
        self.process = process
        lock.unlock()
        let handle = stderrPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // 分块读取并持续排空到 EOF（避免 ssh 因管道缓冲满而阻塞），仅保留前 32KB 诊断。
            while true {
                let data = handle.readData(ofLength: 8192)
                if data.isEmpty { break }
                guard let self else { break }
                self.lock.lock()
                if self.stderrData.count < 32 * 1024 {
                    self.stderrData.append(data.prefix(32 * 1024 - self.stderrData.count))
                }
                self.lock.unlock()
            }
        }
    }

    /// 轮询直到本地端口归属确认（lsof 监听进程 == 隧道子进程）或出现失败/超时。
    private func awaitAttribution(localPort: UInt16) throws {
        let deadline = Date().addingTimeInterval(TimeInterval(connectTimeoutSeconds) + 5.0)
        while Date() < deadline {
            lock.lock()
            let exited = didExit
            let status = exitStatusValue
            lock.unlock()
            if exited {
                let diagnostics = String(decoding: stderrSnapshot(), as: UTF8.self)
                let lowered = diagnostics.lowercased()
                if lowered.contains("address already in use") || lowered.contains("could not bind") {
                    throw TunnelFailure.portConflict(diagnostics: diagnostics)
                }
                throw TunnelFailure.sshExited(status: status ?? -1, diagnostics: diagnostics)
            }
            let attributed = try checkAttribution(localPort: localPort)
            if attributed { return }
            usleep(SystemSSHChainTunnel.attributionPollInterval)
        }
        throw TunnelFailure.attributionTimeout
    }

    /// lsof 验证归属：隧道子进程必须在目标端口 LISTEN；无法验证时抛错而不是拨号。
    private func checkAttribution(localPort: UInt16) throws -> Bool {
        lock.lock()
        let proc = process
        lock.unlock()
        // 进程未登记或已退出时不声称归属；退出分支由 awaitAttribution 的 exit 检查处理。
        guard let proc, proc.isRunning else { return false }
        let pid = proc.processIdentifier
        guard FileManager.default.isExecutableFile(atPath: SystemSSHChainTunnel.lsofExecutable) else {
            throw TunnelFailure.attributionUnavailable("缺少 \(SystemSSHChainTunnel.lsofExecutable)")
        }
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: SystemSSHChainTunnel.lsofExecutable)
        lsof.arguments = ["-nP", "-a", "-p", String(pid), "-iTCP", "-sTCP:LISTEN"]
        lsof.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "LANG": "C"]
        let stdout = Pipe()
        lsof.standardOutput = stdout
        lsof.standardError = Pipe()
        let done = DispatchSemaphore(value: 0)
        lsof.terminationHandler = { _ in done.signal() }
        do {
            try lsof.run()
        } catch {
            throw TunnelFailure.attributionUnavailable("lsof 启动失败：\(error.localizedDescription)")
        }
        if done.wait(timeout: .now() + 3) == .timedOut {
            lsof.terminate()
            throw TunnelFailure.attributionUnavailable("lsof 超时，无法确认端口归属")
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        return SystemSSHChainScan.lsofListensOnPort(text: text, port: localPort)
    }

    private func stderrSnapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return stderrData
    }

    private func teardownProcessOnly() {
        lock.lock()
        let proc = process
        let configURL = tunnelConfigURL
        process = nil
        tunnelConfigURL = nil
        // 复位退出状态：端口冲突重试时，下一跳不得读到上一段子进程的过期退出信息。
        didExit = false
        exitStatusValue = nil
        stderrData = Data()
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
            let softDeadline = Date().addingTimeInterval(0.3)
            while proc.isRunning && Date() < softDeadline { usleep(10_000) }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                let hardDeadline = Date().addingTimeInterval(0.3)
                while proc.isRunning && Date() < hardDeadline { usleep(10_000) }
            }
        }
        if let configURL { SSHConfigWhitelist.removeTemporaryConfig(configURL) }
    }
}