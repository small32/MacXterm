import Foundation
import Network
import Security
import CommonCrypto

enum VNCAuthentication {
    static func parameters(host: String, trustedRootDER: Data?) throws -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        let root = trustedRootDER.flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard trustedRootDER == nil || root != nil else { throw DesktopError.invalidTrustAnchor }
        let policy = SecPolicyCreateSSL(true, host as CFString)
        sec_protocol_options_set_verify_block(options, { _, serverTrust, complete in
            let trust = sec_trust_copy_ref(serverTrust).takeRetainedValue()
            guard SecTrustSetPolicies(trust, policy) == errSecSuccess else { return complete(false) }
            if let root {
                guard SecTrustSetAnchorCertificates(trust, [root] as CFArray) == errSecSuccess,
                      SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return complete(false) }
            }
            complete(SecTrustEvaluateWithError(trust, nil))
        }, DispatchQueue(label: "MacXterm.VNC.Trust"))
        return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    }

    static func response(challenge: Data, password: String) throws -> [UInt8] {
        guard (1...8).contains(password.utf8.count), password.utf8.allSatisfy({ 32...126 ~= $0 }) else {
            throw DesktopError.invalidVNCPassword
        }
        var key = [UInt8](repeating: 0, count: kCCKeySizeDES)
        defer { _ = key.withUnsafeMutableBytes { memset_s($0.baseAddress!, $0.count, 0, $0.count) } }
        // VNCAuth encodes each DES key byte least-significant bit first.
        for (index, byte) in password.utf8.enumerated() {
            for bit in 0..<8 { key[index] |= ((byte >> bit) & 1) << (7 - bit) }
        }
        var output = [UInt8](repeating: 0, count: 16)
        var written = 0
        let status = challenge.withUnsafeBytes { bytes in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES), CCOptions(kCCOptionECBMode),
                    key, kCCKeySizeDES, nil, bytes.baseAddress, bytes.count, &output, 16, &written)
        }
        guard status == kCCSuccess, written == 16 else { throw DesktopError.authenticationFailed }
        return output
    }
}
