import XCTest
@testable import MacXterm

final class ZModemTests: XCTestCase {
    func testRejectsWrongTypesAndSymlinksBeforeLaunching() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("data")
        try Data().write(to: file)
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        for (direction, path) in [(ZModemTransfer.Direction.send(root), root), (.receive(into: file), file), (.send(link), link)] {
            do {
                _ = try ZModemTransfer(direction, tools: [])
                XCTFail("Accepted invalid path")
            } catch {
                XCTAssertEqual(error as? ZModemError, .invalidPath(path))
            }
        }
        do {
            _ = try ZModemTransfer(.send(file), tools: [])
            XCTFail("Started without lrzsz")
        } catch {
            XCTAssertEqual(error as? ZModemError, .missingDependency("lrzsz (brew install lrzsz)"))
        }
    }

    func testLocalLrzszRoundTripAndCollision() throws {
        guard let bin = ProcessInfo.processInfo.environment["LRZSZ_TEST_BIN"] else {
            throw XCTSkip("设置 LRZSZ_TEST_BIN 后运行真实传输测试")
        }
        let tools = [URL(fileURLWithPath: bin)]
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dest = root.appendingPathComponent("received")
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("-test file.bin")
        let target = dest.appendingPathComponent(source.lastPathComponent)
        let payload = Data((0..<262144).map { UInt8(truncatingIfNeeded: $0) })
        try payload.write(to: source)
        for collision in [false, true] {
            if collision { try Data([42]).write(to: target) }
            let receiver = try ZModemTransfer(.receive(into: dest), tools: tools)
            let sender = try ZModemTransfer(.send(source), tools: tools)
            let pumps = DispatchGroup()
            for (from, to) in [(sender, receiver), (receiver, sender)] {
                DispatchQueue.global().async(group: pumps) {
                    do {
                        while let frame = try from.readForPeer() { try to.writeFromPeer(frame) }
                    } catch {
                        XCTFail("Forwarding failed: \(error)")
                    }
                }
            }
            guard pumps.wait(timeout: .now() + 15) == .success else {
                sender.cancel()
                receiver.cancel()
                return XCTFail("Transfer timed out")
            }
            _ = try sender.finish()
            do {
                let files = try receiver.finish()
                XCTAssertFalse(collision)
                XCTAssertEqual(files.map(\.lastPathComponent), [source.lastPathComponent])
            } catch let error as POSIXError {
                XCTAssertTrue(collision)
                XCTAssertEqual(error.code, .EEXIST)
            }
            let contents = try Data(contentsOf: target)
            XCTAssertEqual(contents, collision ? Data([42]) : payload)
            let entries = try fm.contentsOfDirectory(atPath: dest.path)
            XCTAssertEqual(entries, [target.lastPathComponent])
        }
    }
}
