import Darwin
import Foundation
import XCTest
@testable import MacXterm

final class SerialLoopbackTests: XCTestCase {
    func testPhysicalLoopback() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MACXTERM_SERIAL_CONFIRM"] == "TX_RX_LOOPBACK",
              let path = env["MACXTERM_SERIAL_DEVICE"] else {
            throw XCTSkip("Requires a dedicated adapter with TX connected to RX and explicit device confirmation")
        }
        guard path.hasPrefix("/dev/cu."), path.count > 8,
              !path.lowercased().hasPrefix("/dev/cu.bluetooth"),
              !path.lowercased().hasPrefix("/dev/cu.debug-console") else {
            return XCTFail("Select the dedicated serial callout device")
        }
        try verifyLoopback(path: path)
    }

    func testPseudoTerminalLoopback() throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var name = [CChar](repeating: 0, count: 1024)
        guard openpty(&master, &slave, &name, nil, nil) == 0 else { return XCTFail("openpty failed") }
        defer { Darwin.close(master); Darwin.close(slave) }
        var original = termios()
        XCTAssertEqual(tcgetattr(slave, &original), 0)
        try verifyLoopback(path: String(cString: name)) { length in
            var remaining = length
            while remaining > 0 {
                var event = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
                guard poll(&event, 1, 1000) == 1 else { return XCTFail("PTY read timeout") }
                var bytes = [UInt8](repeating: 0, count: min(remaining, 3))
                let count = Darwin.read(master, &bytes, bytes.count)
                guard count > 0 else { return XCTFail("PTY read failed") }
                XCTAssertEqual(Darwin.write(master, bytes, count), count)
                remaining -= count
            }
        }
        var restored = termios()
        XCTAssertEqual(tcgetattr(slave, &restored), 0)
        XCTAssertEqual(restored.c_iflag, original.c_iflag)
        XCTAssertEqual(restored.c_oflag, original.c_oflag)
        XCTAssertEqual(restored.c_lflag, original.c_lflag)
        XCTAssertEqual(restored.c_cflag, original.c_cflag)
        XCTAssertEqual(cfgetospeed(&restored), cfgetospeed(&original))
    }

    private func verifyLoopback(path: String, echo: (Int) -> Void = { _ in }) throws {
        let payload = Data([0, 3, 10, 13, 17, 19, 128, 255] + (0..<8).map { _ in UInt8.random(in: 0...255) })
        let received = DispatchSemaphore(value: 0)
        let closed = DispatchSemaphore(value: 0)
        var output = Data()
        var failed = false
        let port = try SerialPort(path: path, onOutput: { chunk in
            output.append(chunk.prefix(payload.count + 1 - output.count))
            if output.count >= payload.count { received.signal() }
        }, onClose: { error in
            failed = error != nil
            closed.signal()
        })
        defer { port.close() }
        guard try port.write(payload) == payload.count else { return XCTFail("Incomplete serial write") }
        echo(payload.count)
        let result = received.wait(timeout: .now() + 3)
        port.close()
        guard closed.wait(timeout: .now() + 2) == .success else { return XCTFail("Serial close timeout") }
        XCTAssertFalse(failed)
        XCTAssertEqual(result, .success)
        XCTAssertTrue(output == payload, "Serial loopback mismatch")
    }
}
