//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2019 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

@preconcurrency import Crypto
import NIOCore

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// An SSH private key.
///
/// This object identifies a single SSH entity, usually a server. It is used as part of the SSH handshake and key exchange process,
/// and is also presented to clients that want to validate that they are communicating with the appropriate server. Clients use
/// this key to sign data in order to validate their identity as part of user auth.
///
/// Users cannot do much with this key other than construct it, but NIO uses it internally.
public struct NIOSSHPrivateKey: Sendable {
    /// The actual key structure used to perform the key operations.
    internal var backingKey: BackingKey

    private init(backingKey: BackingKey) {
        self.backingKey = backingKey
    }

    public init(ed25519Key key: Curve25519.Signing.PrivateKey) {
        self.backingKey = .ed25519(key)
    }

    public init(p256Key key: P256.Signing.PrivateKey) {
        self.backingKey = .ecdsaP256(key)
    }

    public init(p384Key key: P384.Signing.PrivateKey) {
        self.backingKey = .ecdsaP384(key)
    }

    public init(p521Key key: P521.Signing.PrivateKey) {
        self.backingKey = .ecdsaP521(key)
    }

    #if canImport(Darwin)
    public init(secureEnclaveP256Key key: SecureEnclave.P256.Signing.PrivateKey) {
        self.backingKey = .secureEnclaveP256(key)
    }
    #endif

    /// Creates a private key whose public key and signing operation are supplied by the caller.
    ///
    /// This is intended for algorithms NIOSSH does not implement natively (RSA, ssh-agent backed keys, hardware tokens).
    /// Custom keys can only be used for client public-key user authentication, not as server host keys.
    ///
    /// - Parameters:
    ///   - publicKeyBlob: The SSH wire-format public key blob, as carried in `SSH_MSG_USERAUTH_REQUEST`.
    ///   - algorithm: The public key algorithm name sent in userauth requests. For RSA this is the signature
    ///     algorithm (for example `rsa-sha2-512`), while `publicKeyBlob` still starts with `ssh-rsa`.
    ///   - signer: Signs the raw userauth signable payload and returns the SSH wire-format signature blob
    ///     (`string signature algorithm` followed by `string signature`). Invoked on the channel's event loop.
    ///     This synchronous entry point must not block; use ``init(publicKeyBlob:algorithm:asyncSigner:)`` for
    ///     signers that may wait on a socket, hardware token, or other slow resource.
    public init(publicKeyBlob: Data, algorithm: String, signer: @escaping @Sendable (Data) throws -> Data) {
        let publicKey = NIOSSHPublicKey(backingKey: .custom(algorithm: algorithm, blob: publicKeyBlob))
        self.backingKey = .custom(publicKey: publicKey, signer: .synchronous(signer))
    }

    /// Creates a private key whose custom signing operation completes asynchronously.
    ///
    /// This is intended for signers that can block, such as ssh-agent sockets or hardware tokens. `signer` is
    /// invoked on the channel's event loop with the raw userauth signable payload and a promise that must be
    /// fulfilled exactly once with the SSH wire-format signature blob (`string signature algorithm` followed by
    /// `string signature`). The implementation must return promptly, offloading blocking work to another queue
    /// or thread; it must never wait on the event loop. The event loop does not block on the promise: no
    /// `SSH_MSG_USERAUTH_REQUEST` is written until the promise succeeds, and a failure aborts authentication.
    public init(
        publicKeyBlob: Data,
        algorithm: String,
        asyncSigner: @escaping @Sendable (Data, EventLoopPromise<Data>) -> Void
    ) {
        let publicKey = NIOSSHPublicKey(backingKey: .custom(algorithm: algorithm, blob: publicKeyBlob))
        self.backingKey = .custom(publicKey: publicKey, signer: .asynchronous(asyncSigner))
    }

    // The algorithms that apply to this host key.
    internal var hostKeyAlgorithms: [Substring] {
        switch self.backingKey {
        case .ed25519:
            return ["ssh-ed25519"]
        case .ecdsaP256:
            return ["ecdsa-sha2-nistp256"]
        case .ecdsaP384:
            return ["ecdsa-sha2-nistp384"]
        case .ecdsaP521:
            return ["ecdsa-sha2-nistp521"]
        #if canImport(Darwin)
        case .secureEnclaveP256:
            return ["ecdsa-sha2-nistp256"]
        #endif
        case .custom:
            // Custom signers only implement the userauth payload format; never offer them as host keys.
            return []
        }
    }
}

extension NIOSSHPrivateKey {
    /// The various key types that can be used with NIOSSH.
    internal enum BackingKey {
        case ed25519(Curve25519.Signing.PrivateKey)
        case ecdsaP256(P256.Signing.PrivateKey)
        case ecdsaP384(P384.Signing.PrivateKey)
        case ecdsaP521(P521.Signing.PrivateKey)

        #if canImport(Darwin)
        case secureEnclaveP256(SecureEnclave.P256.Signing.PrivateKey)
        #endif
        case custom(publicKey: NIOSSHPublicKey, signer: NIOSSHCustomSigner)
    }
}

/// A caller-supplied signing operation for `NIOSSHPrivateKey`.
///
/// Synchronous signers run inline on the event loop, preserving the original custom-key API. Asynchronous
/// signers receive an `EventLoopPromise` and are expected to complete it later from wherever their work
/// finishes; user authentication waits on the future without blocking the event loop.
internal enum NIOSSHCustomSigner: Sendable {
    case synchronous(@Sendable (Data) throws -> Data)
    case asynchronous(@Sendable (Data, EventLoopPromise<Data>) -> Void)
}

extension NIOSSHPrivateKey {
    func sign<DigestBytes: Digest>(digest: DigestBytes) throws -> NIOSSHSignature {
        switch self.backingKey {
        case .ed25519(let key):
            let signature = try digest.withUnsafeBytes { ptr in
                try key.signature(for: ptr)
            }
            return NIOSSHSignature(backingSignature: .ed25519(.data(signature)))
        case .ecdsaP256(let key):
            let signature = try digest.withUnsafeBytes { ptr in
                try key.signature(for: ptr)
            }
            return NIOSSHSignature(backingSignature: .ecdsaP256(signature))
        case .ecdsaP384(let key):
            let signature = try digest.withUnsafeBytes { ptr in
                try key.signature(for: ptr)
            }
            return NIOSSHSignature(backingSignature: .ecdsaP384(signature))
        case .ecdsaP521(let key):
            let signature = try digest.withUnsafeBytes { ptr in
                try key.signature(for: ptr)
            }
            return NIOSSHSignature(backingSignature: .ecdsaP521(signature))

        #if canImport(Darwin)
        case .secureEnclaveP256(let key):
            let signature = try digest.withUnsafeBytes { ptr in
                try key.signature(for: ptr)
            }
            return NIOSSHSignature(backingSignature: .ecdsaP256(signature))
        #endif
        case .custom:
            throw NIOSSHError.unknownPublicKey(algorithm: "custom signer only supports userauth payloads")
        }
    }

    func sign(_ payload: UserAuthSignablePayload) throws -> NIOSSHSignature {
        switch self.backingKey {
        case .ed25519(let key):
            let signature = try key.signature(for: payload.bytes.readableBytesView)
            return NIOSSHSignature(backingSignature: .ed25519(.data(signature)))
        case .ecdsaP256(let key):
            let signature = try key.signature(for: payload.bytes.readableBytesView)
            return NIOSSHSignature(backingSignature: .ecdsaP256(signature))
        case .ecdsaP384(let key):
            let signature = try key.signature(for: payload.bytes.readableBytesView)
            return NIOSSHSignature(backingSignature: .ecdsaP384(signature))
        case .ecdsaP521(let key):
            let signature = try key.signature(for: payload.bytes.readableBytesView)
            return NIOSSHSignature(backingSignature: .ecdsaP521(signature))
        #if canImport(Darwin)
        case .secureEnclaveP256(let key):
            let signature = try key.signature(for: payload.bytes.readableBytesView)
            return NIOSSHSignature(backingSignature: .ecdsaP256(signature))
        #endif
        case .custom(_, let signer):
            switch signer {
            case .synchronous(let sign):
                let signature = try sign(Data(payload.bytes.readableBytesView))
                return NIOSSHSignature(backingSignature: .custom(signature))
            case .asynchronous:
                throw NIOSSHError.unknownPublicKey(algorithm: "asynchronous custom signer must be invoked via sign(_:on:)")
            }
        }
    }

    /// Signs a userauth payload, letting asynchronous custom signers finish off the event loop.
    ///
    /// Built-in keys and synchronous custom signers complete inline, exactly as before. For keys created with
    /// ``NIOSSHPrivateKey/init(publicKeyBlob:algorithm:asyncSigner:)`` the signer is invoked on `eventLoop` and the
    /// returned future is fulfilled on that loop once the signer's promise completes. The event loop is never
    /// blocked waiting for the signature (or for anything else the signer does).
    func sign(_ payload: UserAuthSignablePayload, on eventLoop: EventLoop) -> EventLoopFuture<NIOSSHSignature> {
        guard case .custom(_, .asynchronous(let signer)) = self.backingKey else {
            do {
                return eventLoop.makeSucceededFuture(try self.sign(payload))
            } catch {
                return eventLoop.makeFailedFuture(error)
            }
        }
        let payloadBytes = Data(payload.bytes.readableBytesView)
        let promise = eventLoop.makePromise(of: Data.self)
        if eventLoop.inEventLoop {
            signer(payloadBytes, promise)
        } else {
            // Preserve the documented contract (signer runs on `eventLoop`) even for callers outside the loop.
            eventLoop.execute {
                signer(payloadBytes, promise)
            }
        }
        return promise.futureResult.map { signature in
            NIOSSHSignature(backingSignature: .custom(signature))
        }
    }
}

extension NIOSSHPrivateKey {
    /// Obtains the public key for a corresponding private key.
    public var publicKey: NIOSSHPublicKey {
        switch self.backingKey {
        case .ed25519(let privateKey):
            return NIOSSHPublicKey(backingKey: .ed25519(privateKey.publicKey))
        case .ecdsaP256(let privateKey):
            return NIOSSHPublicKey(backingKey: .ecdsaP256(privateKey.publicKey))
        case .ecdsaP384(let privateKey):
            return NIOSSHPublicKey(backingKey: .ecdsaP384(privateKey.publicKey))
        case .ecdsaP521(let privateKey):
            return NIOSSHPublicKey(backingKey: .ecdsaP521(privateKey.publicKey))
        #if canImport(Darwin)
        case .secureEnclaveP256(let privateKey):
            return NIOSSHPublicKey(backingKey: .ecdsaP256(privateKey.publicKey))
        #endif
        case .custom(let publicKey, _):
            return publicKey
        }
    }
}
