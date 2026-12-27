import Foundation
import Network

final class RDPNegotiation: NWProtocolFramerImplementation {
    static let label = "MacXterm.RDP.Negotiation"
    private static let definition = NWProtocolFramer.Definition(implementation: RDPNegotiation.self)

    static func parameters(tls: NWProtocolTLS.Options) -> NWParameters {
        let negotiation = NWProtocolFramer.Options(definition: definition)
        negotiation["tls"] = tls
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols = [negotiation]
        return parameters
    }

    init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        // RDP 在同一 TCP 连接上先协商 X.224，再开始 TLS。请求 SSL | HYBRID，不附加用户 Cookie。
        let request = Data([3, 0, 0, 19, 14, 0xe0, 0, 0, 0, 0, 0, 1, 0, 8, 0, 3, 0, 0, 0])
        framer.writeOutput(data: request)
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        var accepted = false
        let parsed = framer.parseInput(minimumIncompleteLength: 19, maximumLength: 19) { buffer, _ in
            guard let bytes = buffer, bytes.count == 19 else { return 0 }
            // 只接受 X.224 Connection Confirm + RDP_NEG_RSP 选择 HYBRID（NLA）。
            accepted = bytes.starts(with: [3, 0, 0, 19, 14, 0xd0, 0, 0]) &&
                bytes[10] == 0 && bytes[11] == 2 && bytes[13...].elementsEqual([8, 0, 2, 0, 0, 0])
            return bytes.count
        }
        guard parsed else { return 19 }
        guard accepted, let tls = framer.options["tls"] as? NWProtocolTLS.Options else {
            framer.markFailed(error: .posix(.EPROTO))
            return 0
        }
        do {
            try framer.prependApplicationProtocol(options: tls)
            framer.passThroughInput()
            framer.passThroughOutput()
            framer.markReady()
        } catch {
            framer.markFailed(error: .posix(.EPROTO))
        }
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message,
                      messageLength: Int, isComplete: Bool) {}
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
