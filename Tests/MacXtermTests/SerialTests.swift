import Darwin
import Foundation
import XCTest
@testable import MacXterm

final class SerialTests: XCTestCase {
    func testConfiguration() throws {
        var settings = termios()
        let config = SerialConfiguration(baudRate: 9600, dataBits: 7, stopBits: 2, parity: .odd, flowControl: .rtsCts)
        try config.apply(to: &settings)
        XCTAssertEqual(cfgetospeed(&settings), 9600)
        XCTAssertEqual(settings.c_cflag & tcflag_t(CSIZE), tcflag_t(CS7))
        let flags = tcflag_t(PARENB | PARODD | CSTOPB | CRTSCTS)
        XCTAssertEqual(settings.c_cflag & flags, flags)
        try SerialConfiguration(flowControl: .xonXoff).apply(to: &settings)
        XCTAssertEqual(settings.c_cflag & flags, 0)
        XCTAssertEqual(settings.c_iflag, tcflag_t(IXON | IXOFF))
        XCTAssertThrowsError(try SerialConfiguration(baudRate: 0).apply(to: &settings))
        XCTAssertThrowsError(try SerialConfiguration(dataBits: 9).apply(to: &settings))
        XCTAssertThrowsError(try SerialConfiguration(stopBits: 3).apply(to: &settings))
        for path in ["/tmp/file", "/dev/cu.x/../tty", "/dev/tty.x\0extra"] {
            XCTAssertThrowsError(try SerialPort(path: path, onOutput: { _ in }))
        }
    }

    func testWriteAllWritesFullFrameUnderBackpressure() throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var name = [CChar](repeating: 0, count: 1024)
        guard openpty(&master, &slave, &name, nil, nil) == 0 else { return XCTFail("openpty failed") }
        defer { Darwin.close(master); Darwin.close(slave) }
        let path = String(cString: name)
        let port = try SerialPort(path: path, onOutput: { _ in })
        defer { port.close() }
        let payload = Data((0..<131_072).map { UInt8(truncatingIfNeeded: ($0 &* 23) &+ 1) })
        let done = DispatchSemaphore(value: 0)
        var collected = Data()
        let reader = DispatchQueue(label: "serial.test.reader")
        reader.async {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while collected.count < payload.count {
                var pfd = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
                guard poll(&pfd, 1, 3000) == 1 else { break }
                let n = Darwin.read(master, &buffer, buffer.count)
                guard n > 0 else { break }
                collected.append(contentsOf: buffer.prefix(n))
            }
            done.signal()
        }
        XCTAssertTrue(port.writeAll(payload, timeout: 8), "writeAll 应在 EAGAIN 背压下写满整帧")
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(collected, payload)
    }

    func testPseudoTerminalDuplexAndClose() throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var name = [CChar](repeating: 0, count: 1024)
        guard openpty(&master, &slave, &name, nil, nil) == 0 else { return XCTFail("openpty failed") }
        defer { Darwin.close(master); Darwin.close(slave) }
        let path = String(cString: name)
        var original = termios()
        XCTAssertEqual(tcgetattr(slave, &original), 0)
        let received = DispatchSemaphore(value: 0)
        let closed = DispatchSemaphore(value: 0)
        let input = Data([0, 3, 13, 10, 17, 19, 255])
        var output = Data()
        let port = try SerialPort(path: path, onOutput: { chunk in
            output.append(chunk)
            if output.count >= input.count { received.signal() }
        }, onClose: { _ in closed.signal() })
        defer { port.close() }
        XCTAssertTrue(port.isOpen)
        XCTAssertThrowsError(try SerialPort(path: path, onOutput: { _ in }))
        XCTAssertEqual(input.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }, input.count)
        XCTAssertEqual(received.wait(timeout: .now() + 2), .success)
        let reply = Data([255, 0, 10, 13])
        XCTAssertEqual(try port.write(reply), reply.count)
        var event = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 64)
        guard poll(&event, 1, 2000) == 1 else { return XCTFail("No reply") }
        let count = Darwin.read(master, &buffer, buffer.count)
        XCTAssertEqual(Data(buffer.prefix(max(count, 0))), reply)
        port.close()
        port.close()
        XCTAssertFalse(port.isOpen)
        XCTAssertThrowsError(try port.write(reply))
        guard closed.wait(timeout: .now() + 2) == .success else { return XCTFail("Close timed out") }
        XCTAssertEqual(output, input)
        var restored = termios()
        XCTAssertEqual(tcgetattr(slave, &restored), 0)
        XCTAssertEqual(restored.c_lflag, original.c_lflag)
        XCTAssertEqual(restored.c_iflag, original.c_iflag)
        let reopened = try SerialPort(path: path, onOutput: { _ in }, onClose: { _ in closed.signal() })
        reopened.close()
        XCTAssertEqual(closed.wait(timeout: .now() + 2), .success)
    }
}
