import Foundation
import NIOCore
import NIOSSH

/// SSH Shell 会话：完成认证后打开远程 shell（PTY + ShellRequest），
/// 提供 启动/输入/输出/退出 四个回调供 UI 直接调用。
///
/// 用法：
/// ```swift
/// let session = SSHSession(connection: conn)
/// session.onOutput = { data in screen.feed(data) }
/// session.onExit = { code in ... }
/// try session.start(cols: 120, rows: 32)
/// session.write("ls\n")
/// ```
public final class SSHSession {
    public var onOutput: ((Data) -> Void)?
    public var onExit: ((Int32?) -> Void)?

    public private(set) var isRunning = false
    public private(set) var isStarted = false
    public private(set) var exitStatus: Int32?

    private let connection: SSHConnection
    private var childChannel: Channel?
    private var shellHandler: SSHSessionChannelHandler?
    private var exitNotified = false

    public init(connection: SSHConnection) {
        self.connection = connection
    }

    /// 启动远程 shell（等待通道打开与 shell 请求被接受）。
    public func start(cols: UInt16 = 120, rows: UInt16 = 32) throws {
        guard !isStarted else { throw SSHError.channelFailed("会话已启动") }
        guard connection.isHandshakeComplete, connection.isActive else {
            throw SSHError.notConnected
        }
        let channel = try connection.makeSessionChannel()
        let handler = SSHSessionChannelHandler(cols: cols, rows: rows, terminalType: connection.config.terminalType)
        self.shellHandler = handler
        self.childChannel = channel
        handler.onOutput = { [weak self] data in
            DispatchQueue.main.async { self?.onOutput?(data) }
        }
        handler.onExit = { [weak self] status in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if !self.exitNotified {
                    self.exitNotified = true
                    self.exitStatus = status
                    self.isRunning = false
                    self.onExit?(status)
                }
            }
        }
        try handler.attach(to: channel, timeout: connection.config.timeout)
        isStarted = true
        isRunning = true
    }

    /// 向远程 shell 写入输入（UTF-8）。
    public func write(_ text: String) {
        write(data: Data(text.utf8))
    }

    /// 向远程 shell 写入原始字节。
    public func write(data: Data) {
        guard isRunning, let handler = shellHandler else { return }
        handler.write(data)
    }

    /// 调整远端的 PTY 窗口大小。
    public func resize(cols: UInt16, rows: UInt16) {
        guard isRunning, let handler = shellHandler else { return }
        handler.resize(cols: cols, rows: rows)
    }

    /// 关闭远程 shell。
    public func close() {
        guard isStarted else { return }
        isRunning = false
        shellHandler?.close()
    }
}

/// SSH shell 通道的 NIO handler：处理通道数据、请求事件与退出状态。
final class SSHSessionChannelHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    var onOutput: ((Data) -> Void)?
    var onExit: ((Int32?) -> Void)?

    private weak var context: ChannelHandlerContext?
    private var acceptance: EventLoopPromise<Void>?
    private var deadline: Scheduled<Void>?
    private var awaitingShell = false
    private let cols: UInt16
    private let rows: UInt16
    private let terminalType: String
    private var exitStatus: Int32?

    init(cols: UInt16, rows: UInt16, terminalType: String) {
        self.cols = cols
        self.rows = rows
        self.terminalType = terminalType
    }

    /// 把 handler 挂到 child channel 并发出 pty + shell 请求（阻塞到请求被接受/拒绝）。
    func attach(to channel: Channel, timeout: TimeInterval) throws {
        do {
            try channel.eventLoop.flatSubmit { [self] in
                let promise = channel.eventLoop.makePromise(of: Void.self)
                self.acceptance = promise
                let delay = TimeAmount.milliseconds(Int64(max(1, min(timeout * 1000, 120_000))))
                self.deadline = channel.eventLoop.scheduleTask(in: delay) { [weak self] in
                    self?.deadline = nil
                    self?.finishStartup(.failure(SSHError.timeout))
                }
                channel.pipeline.addHandler(self).whenFailure { self.finishStartup(.failure($0)) }
                return promise.futureResult
            }.wait()
        } catch {
            channel.close(promise: nil)
            if let error = error as? SSHError { throw error }
            throw SSHError.channelFailed("\(error)")
        }
    }

    private func finishStartup(_ result: Result<Void, Error>) {
        guard let promise = acceptance else { return }
        acceptance = nil
        deadline?.cancel()
        deadline = nil
        promise.completeWith(result)
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        _ = context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
        let ptyRequest = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: terminalType,
            terminalCharacterWidth: Int(cols),
            terminalRowHeight: Int(rows),
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )
        context.triggerUserOutboundEvent(ptyRequest).whenFailure { self.finishStartup(.failure($0)) }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        finishStartup(.failure(SSHError.notConnected))
    }

    private func acceptRequest(context: ChannelHandlerContext) {
        if awaitingShell {
            finishStartup(.success(()))
            return
        }
        // SSH 的回复不含请求编号，必须等 PTY 确认后才能请求 shell。
        awaitingShell = true
        let shell = SSHChannelRequestEvent.ShellRequest(wantReply: true)
        context.triggerUserOutboundEvent(shell).whenFailure { self.finishStartup(.failure($0)) }
    }

    private func failIfStarting() {
        if acceptance != nil {
            finishStartup(.failure(SSHError.channelFailed("远端在启动完成前关闭了会话")))
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = channelData.data else { return }
        // 只把 stdout/stdin 主通道数据转发给屏幕；stderr 也转发（终端里两者合并显示）。
        onOutput?(Data(buffer.readableBytesView))
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if acceptance != nil {
            if event is ChannelSuccessEvent {
                acceptRequest(context: context)
                return
            }
            if event is ChannelFailureEvent {
                let request = awaitingShell ? "shell" : "PTY"
                finishStartup(.failure(SSHError.channelFailed("远端拒绝了 \(request) 请求")))
                return
            }
            if event as? ChannelEvent == .inputClosed { failIfStarting() }
        }
        if let exit = event as? SSHChannelRequestEvent.ExitStatus {
            failIfStarting()
            exitStatus = Int32(truncatingIfNeeded: exit.exitStatus)
            onExit?(exitStatus)
        } else if event is SSHChannelRequestEvent.ExitSignal {
            failIfStarting()
            // 远端被信号终止：没有退出码，仍通知退出，等通道关闭后由 channelInactive 兜底。
            onExit?(exitStatus)
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        failIfStarting()
        onExit?(exitStatus)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finishStartup(.failure(error))
        context.close(promise: nil)
    }

    // MARK: - 对外操作

    func write(_ data: Data) {
        guard let eventLoop = context?.eventLoop else { return }
        eventLoop.execute {
            guard let context = self.context else { return }
            var buffer = context.channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            let channelData = SSHChannelData(type: .channel, data: .byteBuffer(buffer))
            context.writeAndFlush(NIOAny(channelData), promise: nil)
        }
    }

    func resize(cols: UInt16, rows: UInt16) {
        guard let eventLoop = context?.eventLoop else { return }
        eventLoop.execute {
            guard let context = self.context else { return }
            let event = SSHChannelRequestEvent.WindowChangeRequest(
                terminalCharacterWidth: Int(cols),
                terminalRowHeight: Int(rows),
                terminalPixelWidth: 0,
                terminalPixelHeight: 0
            )
            context.triggerUserOutboundEvent(event).whenFailure { _ in }
        }
    }

    func close() {
        guard let eventLoop = context?.eventLoop else { return }
        eventLoop.execute {
            self.context?.close(promise: nil)
        }
    }
}
