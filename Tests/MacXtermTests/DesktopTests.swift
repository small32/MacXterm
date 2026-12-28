import Darwin
import Foundation
import XCTest
@testable import MacXterm

final class DesktopTests: XCTestCase {
    func testDesktopBookmarks() throws {
        let rdp = try DesktopEndpoint(bookmark: BookmarkRecord.decode("#91#4%desktop%%user").get())
        XCTAssertEqual(rdp.kind, .rdp)
        XCTAssertEqual(rdp.host, "desktop")
        XCTAssertEqual(rdp.port, 3389)
        XCTAssertEqual(rdp.username, "user")
        XCTAssertNil(try? VNCClient(endpoint: rdp, allowUnencryptedNone: true))
        let vnc = try DesktopEndpoint(bookmark: BookmarkRecord.decode(BookmarkTemplate.skeleton(for: 128)!).get())
        XCTAssertEqual(vnc.kind, .vnc)
        XCTAssertEqual(vnc.port, 5900)
        XCTAssertNil(vnc.username)
        XCTAssertNil(try? VNCClient(endpoint: vnc))
        XCTAssertNil(try? DesktopEndpoint(bookmark: BookmarkRecord.decode("#128#5%host%65536").get()))
    }

    private let banner = Array("RFB 003.008\n".utf8)
    private var serverInit: [UInt8] {
        banner + [1,1, 0,0,0,0, 0,2,0,2] + Array(repeating: 0, count: 16) + [0,0,0,2, 65,66]
    }

    func testLoopbackFramesAndInput() throws {
        let full: [UInt8] = [0,0,0,1, 0,0,0,0,0,2,0,2, 0,0,0,0,
                             1,2,3,0, 4,5,6,0, 7,8,9,0, 10,11,12,0]
        let patch: [UInt8] = [2, 0,0,0,1, 0,1,0,0,0,1,0,1, 0,0,0,0, 20,21,22,0]
        let sent = try loopback(serverInit + full + patch, expected: 95) { client in
            let name = try client.connect()
            XCTAssertEqual(name, "AB")
            let first = try client.nextFrame()
            XCTAssertEqual(first.image?.width, 2)
            XCTAssertEqual(first.image?.height, 2)
            try client.sendKey(0xff0d, down: true)
            try client.sendPointer(x: 9, y: -1, buttons: 1)
            let second = try client.nextFrame()
            XCTAssertEqual(Array(first.rgba), [1,2,3,255, 4,5,6,255, 7,8,9,255, 10,11,12,255])
            XCTAssertEqual(Array(second.rgba), [1,2,3,255, 20,21,22,255, 7,8,9,255, 10,11,12,255])
        }
        let expectedSent = banner + [1, 0,0,0,0,32,24,0,1,0,255,0,255,0,255,0,8,16,0,0,0,
                                       2,0,0,6, 0,0,0,7, 255,255,254,252, 0,0,0,16, 0,0,0,5, 0,0,0,1, 0,0,0,0,
                                       3,0,0,0,0,0,0,2,0,2,
                                       4,1,0,0,0,0,255,13, 5,1,0,1,0,0, 3,1,0,0,0,0,0,2,0,2]
        XCTAssertEqual(sent, expectedSent)
    }

    func testRefusePasswordOnlyServer() throws {
        _ = try loopback(banner + [1,2], expected: 12) { client in
            do { _ = try client.connect(); XCTFail("accepted VNC authentication") }
            catch { XCTAssertEqual(error as? DesktopError, .authenticationRequired) }
        }
    }

    func testRejectOutOfBoundsRectangle() throws {
        _ = try loopback(serverInit + [0,0,0,1, 0,1,0,0,0,2,0,1, 0,0,0,0], expected: 51) { client in
            _ = try client.connect()
            do { _ = try client.nextFrame(); XCTFail("accepted invalid rectangle") }
            catch { XCTAssertEqual(error as? DesktopError, .invalidFrame) }
        }
    }

    private func loopback(_ response: [UInt8], expected: Int, run: (VNCClient) throws -> Void) throws -> [UInt8] {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DesktopError.closed }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ready = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 1) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard ready else { throw DesktopError.closed }
        let port = UInt16(bigEndian: address.sin_port)
        let record = BookmarkTemplate.record(for: .vnc, host: "127.0.0.1", port: port, user: nil)!
        let client = try VNCClient(endpoint: DesktopEndpoint(bookmark: record), allowUnencryptedNone: true)
        defer { client.close() }
        let accepted = DispatchGroup()
        final class Peer: @unchecked Sendable { var socket: Int32 = -1 }
        let peer = Peer()
        DispatchQueue.global().async(group: accepted) {
            var listener = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&listener, 1, 5000) == 1 else { return }
            peer.socket = accept(fd, nil, nil)
            guard peer.socket >= 0 else { return }
            var flag: Int32 = 1
            setsockopt(peer.socket, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout.size(ofValue: flag)))
            _ = response.withUnsafeBytes { send(peer.socket, $0.baseAddress, $0.count, 0) }
        }
        defer {
            accepted.wait()
            if peer.socket >= 0 { Darwin.close(peer.socket) }
        }
        try run(client)
        accepted.wait()
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(peer.socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var bytes = [UInt8](repeating: 0, count: expected)
        let received = recv(peer.socket, &bytes, expected, MSG_WAITALL)
        XCTAssertEqual(received, expected)
        return bytes
    }
}
