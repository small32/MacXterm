import Foundation
import NIOCore
import NIOSSH

/// SSH 子通道上的 SFTP 帧收发器：缓冲入站字节、按 request id 匹配响应、失败时清理所有等待者。
/// 所有状态只在 channel 的 event loop 上访问。
final class SFTPClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private var context: ChannelHandlerContext?
    private var buffer = Data()
    private var pending: [UInt32: EventLoopPromise<SFTPResponse>] = [:]
    private var versionPromise: EventLoopPromise<Void>?
    private var closed = false
    private var closeError: Error?

    /// attach 时等待 subsystem 请求被接受。
    var subsystemAcceptance: EventLoopPromise<Void>?

    /// 发送 SFTP 帧（任意线程调用，内部派发到 event loop）。
    func send(_ frame: Data, eventLoop: EventLoop, channel: Channel) {
        eventLoop.execute {
            if self.closed {
                return
            }
            var buf = channel.allocator.buffer(capacity: frame.count)
            buf.writeBytes(frame)
            let channelData = SSHChannelData(type: .channel, data: .byteBuffer(buf))
            self.context?.writeAndFlush(NIOAny(channelData), promise: nil)
        }
    }

    /// 在当前 handler 的 event loop 上注册并发送一个带 id 的请求。
    func request(id: UInt32, frame: Data, eventLoop: EventLoop, channel: Channel) -> EventLoopFuture<SFTPResponse> {
        let promise = eventLoop.makePromise(of: SFTPResponse.self)
        eventLoop.execute {
            if self.closed {
                promise.fail(self.closeError ?? SftpError.notConnected)
                return
            }
            self.pending[id] = promise
            var buf = channel.allocator.buffer(capacity: frame.count)
            buf.writeBytes(frame)
            let channelData = SSHChannelData(type: .channel, data: .byteBuffer(buf))
            self.context?.writeAndFlush(NIOAny(channelData), promise: nil)
        }
        return promise.futureResult
    }

    /// 等在 event loop 上收到 VERSION。
    func waitVersion(eventLoop: EventLoop) -> EventLoopFuture<Void> {
        let promise = eventLoop.makePromise(of: Void.self)
        eventLoop.execute {
            if self.closed {
                promise.fail(self.closeError ?? SftpError.notConnected)
            } else {
                self.versionPromise = promise
            }
        }
        return promise.futureResult
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        _ = context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case .byteBuffer(let buf) = channelData.data else { return }
        buffer.append(Data(buf.readableBytesView))
        drainBuffer()
    }

    private func drainBuffer() {
        while let (frame, consumed) = SFTPWire.decodeFrame(from: buffer) {
            buffer.removeFirst(consumed)
            let response: SFTPResponse
            do {
                response = try SFTPResponse.decode(frame)
            } catch {
                failAll(error)
                continue
            }
            switch response {
            case .version:
                versionPromise?.succeed(())
                versionPromise = nil
            case .status(let id, _, _), .handle(let id, _), .data(let id, _),
                 .name(let id, _), .attrs(let id, _):
                if let promise = pending.removeValue(forKey: id) {
                    promise.succeed(response)
                }
            }
        }
    }

    private func failAll(_ error: Error) {
        closed = true
        closeError = error
        versionPromise?.fail(error)
        versionPromise = nil
        subsystemAcceptance?.fail(error)
        subsystemAcceptance = nil
        let promises = pending
        pending.removeAll()
        for (_, p) in promises { p.fail(error) }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is ChannelFailureEvent {
            // subsystem 请求被拒
            let error = SftpError.protocolError("服务器拒绝打开 sftp 子系统")
            subsystemAcceptance?.fail(error)
            subsystemAcceptance = nil
        } else if event is ChannelSuccessEvent {
            subsystemAcceptance?.succeed(())
            subsystemAcceptance = nil
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        failAll(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        failAll(SftpError.notConnected)
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
    }
}
