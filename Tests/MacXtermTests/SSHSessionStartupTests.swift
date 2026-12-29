import XCTest
import Foundation
import Darwin
import NIOCore
import NIOPosix
import NIOSSH
@testable import MacXterm

private final class SSHStartupPeer: ChannelOutboundHandler {
    typealias OutboundIn = SSHChannelData
    enum Reply { case success, failure, close, silence }
    let replies: [Reply]
    var requests: [String] = []

    init(_ replies: [Reply]) { self.replies = replies }

    func triggerUserOutboundEvent(context: ChannelHandlerContext, event: Any, promise: EventLoopPromise<Void>?) {
        if let pty = event as? SSHChannelRequestEvent.PseudoTerminalRequest, pty.wantReply {
            requests.append("PTY \(pty.terminalCharacterWidth)x\(pty.terminalRowHeight)")
        } else if let shell = event as? SSHChannelRequestEvent.ShellRequest, shell.wantReply {
            requests.append("shell")
        } else {
            requests.append("unexpected")
        }
        let reply = requests.count <= replies.count ? replies[requests.count - 1] : .silence
        promise?.succeed(())
        let channel = context.channel
        context.eventLoop.execute {
            switch reply {
            case .success: channel.pipeline.fireUserInboundEventTriggered(ChannelSuccessEvent())
            case .failure: channel.pipeline.fireUserInboundEventTriggered(ChannelFailureEvent())
            case .close: channel.close(promise: nil)
            case .silence: break
            }
        }
    }
}

final class SSHSessionStartupTests: XCTestCase {
    private func start(_ replies: [SSHStartupPeer.Reply], expected: [String]) throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw SSHError.channelFailed("pipe") }
        let channel = try NIOPipeBootstrap(group: group)
            .takingOwnershipOfDescriptors(input: fds[0], output: fds[1]).wait()
        defer { try? channel.close().wait() }
        let peer = SSHStartupPeer(replies)
        try channel.pipeline.addHandler(peer).wait()
        defer { XCTAssertEqual(peer.requests, expected) }
        let handler = SSHSessionChannelHandler(cols: 98, rows: 41, terminalType: "xterm")
        try handler.attach(to: channel, timeout: replies.contains(.silence) ? 0.1 : 2)
    }

    func testShellRequiresTwoRemoteAcknowledgements() throws {
        try start([.success, .success], expected: ["PTY 98x41", "shell"])
        XCTAssertThrowsError(try start([.failure], expected: ["PTY 98x41"])) { error in
            XCTAssertEqual(error as? SSHError, .channelFailed("远端拒绝了 PTY 请求"))
        }
        XCTAssertThrowsError(try start([.success, .failure], expected: ["PTY 98x41", "shell"])) { error in
            XCTAssertEqual(error as? SSHError, .channelFailed("远端拒绝了 shell 请求"))
        }
    }

    func testShellStartupStopsOnCloseOrTimeout() {
        XCTAssertThrowsError(try start([.close], expected: ["PTY 98x41"])) { error in
            XCTAssertNotEqual(error as? SSHError, .timeout)
        }
        XCTAssertThrowsError(try start([.success, .silence], expected: ["PTY 98x41", "shell"])) { error in
            XCTAssertEqual(error as? SSHError, .timeout)
        }
    }

    func testResizeIsRememberedWithoutLiveConnection() {
        let controller = MXSSHReconnectController(config: SSHConfig(host: "example.test", user: "test"))
        controller.resize(cols: 98, rows: 41)
        controller.resize(cols: 0, rows: 0)
        XCTAssertEqual(controller.terminalSize.cols, 98)
        XCTAssertEqual(controller.terminalSize.rows, 41)
        XCTAssertFalse(controller.write(Data([65])))
        XCTAssertNil(controller.backendHint)
    }
}
