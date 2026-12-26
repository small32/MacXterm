import Darwin
import Foundation
import XCTest
@testable import MacXterm

/// 线程安全的 Int32 容器，供本地监听线程与测试主线程之间传递已接受的连接描述符。
private final class LockedInt32: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int32 = -1
    var value: Int32 {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
    func set(_ newValue: Int32) {
        lock.lock(); stored = newValue; lock.unlock()
    }
}

/// 验证实际 FreeRDP 客户端会连接到指定本机端点并可被停止。
/// 只发送合成的拒绝响应，不代表 RDP 登录或桌面显示成功。
final class RDPLoopbackTests: XCTestCase {
    @MainActor
    func testFreeRDPConnectsToLoopbackEndpointAndStops() async throws {
        guard let binary = ProcessInfo.processInfo.environment["MACXTERM_TEST_FREERDP_BIN"] else {
            throw XCTSkip("设置 MACXTERM_TEST_FREERDP_BIN 指向 FreeRDP 3 客户端（例如 sdl-freerdp）")
        }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { return XCTFail("无法创建本地 RDP 测试端口") }
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var addressSize = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, addressSize) == 0 && Darwin.listen(listener, 1) == 0 && getsockname(listener, $0, &addressSize) == 0
            }
        }
        guard bound else { return XCTFail("无法绑定本地 RDP 测试端口") }
        let port = UInt16(bigEndian: address.sin_port)
        let endpoint = try DesktopEndpoint(bookmark: BookmarkRecord(typeCode: 91, fields: ["4", "127.0.0.1", String(port), "user"], tailGroups: []))
        let client = try RDPClient(endpoint: endpoint, executable: URL(fileURLWithPath: binary)) { "loopback-only-password" }
        let accepted = LockedInt32()
        DispatchQueue.global().async {
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(listener, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            accepted.set(Darwin.accept(listener, nil, nil))
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while accepted.value < 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let connected = accepted.value
        if connected >= 0 {
            // 发送合成的非 RDP 拒绝响应，随后关闭连接，避免测试伪装成登录成功。
            _ = send(connected, [0x03,0,0,0x13,0x0e,0,0,0,0,0,1,0,8,0,0,0,0], 17, 0)
            close(connected)
        }
        XCTAssertGreaterThanOrEqual(connected, 0, "FreeRDP 应连接指定回环端口")
        try await Task.sleep(for: .milliseconds(300))
        client.stop()
        let stopDeadline = ContinuousClock.now + .seconds(3)
        while client.isRunning && ContinuousClock.now < stopDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(client.isRunning, "stop() 应结束 FreeRDP 进程")
    }
}
