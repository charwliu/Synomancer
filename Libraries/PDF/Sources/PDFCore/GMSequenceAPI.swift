import Foundation
import PDFObjectStore
import Security
import os

extension PDFGMEnvelope {
    /// Standard Swift input or explicitly requested output.
    public typealias ByteStream = AsyncThrowingStream<Data, Error>

    public struct VerifiedStream {
        public let content: ContentStream
        public let signers: [SignerInfo]

        /// Discard unread content. Already verified signer information remains available.
        public func cancel() { content.cancel() }

        public func withThrowingStream<T: Sendable>(
            isolation: isolated (any Actor)? = #isolation,
            _ body: (ByteStream) async throws -> T
        ) async rethrows -> T {
            try await content.withThrowingStream(isolation: isolation, body)
        }

        fileprivate init(_ result: GMEnvelope.AsyncResult) {
            content = ContentStream(result.pull)
            signers = result.signers.map(SignerInfo.init)
        }
    }

    // Iterators need not be Sendable. Transfer exclusive ownership out of
    // the slot before suspending, never holding the lock across next().
    private struct Cursor<I: AsyncIteratorProtocol>: Sendable {
        private let slot: OSAllocatedUnfairLock<(I, Data)?>

        init(_ iterator: sending I) {
            slot = OSAllocatedUnfairLock(uncheckedState: (iterator, Data()))
        }

        private func take() -> (I, Data)? {
            slot.withLockUnchecked { state in
                defer { state = nil }
                return state
            }
        }

        @Sendable func read(_ limit: Int) async throws -> Data where I.Element == Data {
            guard var (iterator, rest) = take() else { throw PDFObjectError.invalid }
            while rest.isEmpty {
                try Task.checkCancellation()
                guard let chunk = try await iterator.next() else {
                    try Task.checkCancellation()
                    return Data()
                }
                rest = chunk
            }
            let part = rest.prefix(limit)
            rest = rest.count == part.count ? Data() : rest.dropFirst(part.count)
            slot.withLockUnchecked { $0 = (iterator, rest) }
            return Data(part)
        }

        @Sendable func block() async throws -> Data? where I.Element == UInt8 {
            guard var (iterator, _) = take() else { return nil }
            var bytes = Data()
            while bytes.count < 64 << 10 {
                try Task.checkCancellation()
                guard let byte = try await iterator.next() else {
                    try Task.checkCancellation()
                    return bytes.isEmpty ? nil : bytes
                }
                bytes.append(byte)
            }
            slot.withLockUnchecked { $0 = (iterator, Data()) }
            return bytes
        }
    }

    private static func reader<S: AsyncSequence>(_ source: sending S) -> AsyncRead where S.Element == Data {
        let cursor = Cursor(source.makeAsyncIterator())
        return cursor.read
    }

    /// Consume an async byte source such as URLSession.AsyncBytes in blocks.
    public static func chunks<S: AsyncSequence>(of bytes: sending S) -> ContentStream where S.Element == UInt8 {
        let cursor = Cursor(bytes.makeAsyncIterator())
        return ContentStream(cursor.block)
    }

    /// A known length allows the consumer to drive encryption directly.
    /// Without a length the input must be measured before emitting DER.
    public static func seal<S: AsyncSequence>(_ source: sending S, for certificates: [SecCertificate],
                                             cipher: Cipher = .sm4GCM, contentLength: Int? = nil,
                                             isolation: isolated (any Actor)? = #isolation)
        async throws -> ContentStream where S.Element == Data {
        try await ContentStream(GMEnvelope.encode(reader(source), recipients: certificates, cipher: cipher.method,
                                                 signing: nil, contentLength: contentLength))
    }

    public static func open<S: AsyncSequence>(_ source: sending S, with identity: PDFRecipientIdentity,
                                             cipher: Cipher = .sm4GCM, isolation: isolated (any Actor)? = #isolation)
        async throws -> ContentStream where S.Element == Data {
        try await ContentStream(GMEnvelope.processAsync(reader(source), with: identity.credential, cipher: cipher.method,
                                                       policy: nil, export: true).pull)
    }

    public static func sign<S: AsyncSequence>(_ source: sending S, using signer: PDFSM2Signer,
                                             detached: Bool = false, isolation: isolated (any Actor)? = #isolation)
        async throws -> ContentStream where S.Element == Data {
        try await sign(source, options: .init(signers: [.init(signer)]), detached: detached)
    }

    public static func sign<S: AsyncSequence>(_ source: sending S, options: SigningOptions,
                                             detached: Bool = false, isolation: isolated (any Actor)? = #isolation)
        async throws -> ContentStream where S.Element == Data {
        try await ContentStream(GMEnvelope.encode(reader(source), signing: options.value, detached: detached))
    }

    public static func signAndSeal<S: AsyncSequence>(_ source: sending S, using signer: PDFSM2Signer,
                                                    for certificates: [SecCertificate], cipher: Cipher = .sm4GCM,
                                                    isolation: isolated (any Actor)? = #isolation)
        async throws -> ContentStream where S.Element == Data {
        try await signAndSeal(source, options: .init(signers: [.init(signer)]), for: certificates, cipher: cipher)
    }

    public static func signAndSeal<S: AsyncSequence>(_ source: sending S, options: SigningOptions,
                                                    for certificates: [SecCertificate], cipher: Cipher = .sm4GCM,
                                                    isolation: isolated (any Actor)? = #isolation)
        async throws -> ContentStream where S.Element == Data {
        try await ContentStream(GMEnvelope.encode(reader(source), recipients: certificates, cipher: cipher.method, signing: options.value))
    }

    /// The signature and detached content can come from different transports.
    public static func verify<S: AsyncSequence, D: AsyncSequence>(
        _ source: sending S, policy: VerificationPolicy, detachedContent: sending D,
        exportContent: Bool = true, isolation: isolated (any Actor)? = #isolation
    ) async throws -> VerifiedStream where S.Element == Data, D.Element == Data {
        try await VerifiedStream(GMEnvelope.processAsync(reader(source), policy: policy.value,
                                                        detached: reader(detachedContent), export: exportContent))
    }

    public static func verify<S: AsyncSequence, D: AsyncSequence>(
        _ source: sending S, certificate: SecCertificate, detachedContent: sending D,
        exportContent: Bool = true, isolation: isolated (any Actor)? = #isolation
    ) async throws -> VerifiedStream where S.Element == Data, D.Element == Data {
        try await verify(source, policy: .pinned([certificate]), detachedContent: detachedContent,
                         exportContent: exportContent)
    }

    public static func verify<S: AsyncSequence, D: AsyncSequence>(
        _ source: sending S, signers: [SecCertificate], anchors: [SecCertificate], revocation: RevocationService,
        detachedContent: sending D, exportContent: Bool = true, isolation: isolated (any Actor)? = #isolation
    ) async throws -> VerifiedStream where S.Element == Data, D.Element == Data {
        try await verifyOnline(reader(source), signers: signers, anchors: anchors, revocation: revocation,
                               detached: reader(detachedContent), export: exportContent)
    }

    public static func verify<S: AsyncSequence>(_ source: sending S, policy: VerificationPolicy,
                                               detachedContent: sending S? = nil, exportContent: Bool = true,
                                               isolation: isolated (any Actor)? = #isolation)
        async throws -> VerifiedStream where S.Element == Data {
        let external: AsyncRead?
        if let detachedContent { external = reader(detachedContent) } else { external = nil }
        return try await VerifiedStream(GMEnvelope.processAsync(reader(source), policy: policy.value,
                                                               detached: external, export: exportContent))
    }

    public static func verify<S: AsyncSequence>(_ source: sending S, certificate: SecCertificate,
                                               detachedContent: sending S? = nil, exportContent: Bool = true,
                                               isolation: isolated (any Actor)? = #isolation)
        async throws -> VerifiedStream where S.Element == Data {
        try await verify(source, policy: .pinned([certificate]), detachedContent: detachedContent, exportContent: exportContent)
    }

    public static func openAndVerify<S: AsyncSequence>(_ source: sending S, with identity: PDFRecipientIdentity,
                                                      policy: VerificationPolicy, cipher: Cipher = .sm4GCM,
                                                      exportContent: Bool = true, isolation: isolated (any Actor)? = #isolation)
        async throws -> VerifiedStream where S.Element == Data {
        try await VerifiedStream(GMEnvelope.processAsync(reader(source), with: identity.credential, cipher: cipher.method,
                                                        policy: policy.value, export: exportContent))
    }

    public static func openAndVerify<S: AsyncSequence>(_ source: sending S, with identity: PDFRecipientIdentity,
                                                      certificate: SecCertificate, cipher: Cipher = .sm4GCM,
                                                      exportContent: Bool = true, isolation: isolated (any Actor)? = #isolation)
        async throws -> VerifiedStream where S.Element == Data {
        try await openAndVerify(source, with: identity, policy: .pinned([certificate]), cipher: cipher,
                                exportContent: exportContent)
    }

    public static func verify<S: AsyncSequence>(_ source: sending S, signers: [SecCertificate],
                                               anchors: [SecCertificate], revocation: RevocationService,
                                               detachedContent: sending S? = nil, exportContent: Bool = true,
                                               isolation: isolated (any Actor)? = #isolation)
        async throws -> VerifiedStream where S.Element == Data {
        let external: AsyncRead?
        if let detachedContent { external = reader(detachedContent) } else { external = nil }
        return try await verifyOnline(reader(source), signers: signers, anchors: anchors, revocation: revocation,
                                      detached: external, export: exportContent)
    }

    private static func verifyOnline(_ source: @escaping AsyncRead, signers: [SecCertificate],
                                     anchors: [SecCertificate], revocation: RevocationService,
                                     detached: AsyncRead?, export: Bool, isolation: isolated (any Actor)? = #isolation)
        async throws -> VerifiedStream {
        let result = try await GMEnvelope.processAsync(source, policy: (signers, anchors, [], Date(), true),
                                                       detached: detached, export: export)
        try await revocation.check(result.signers.map { $0.path.map { SecCertificateCopyData($0) as Data } })
        try Task.checkCancellation()
        return VerifiedStream(result)
    }

    public static func openAndVerify<S: AsyncSequence>(_ source: sending S, with identity: PDFRecipientIdentity,
                                                      signers: [SecCertificate], anchors: [SecCertificate],
                                                      revocation: RevocationService, cipher: Cipher = .sm4GCM,
                                                      exportContent: Bool = true, isolation: isolated (any Actor)? = #isolation)
        async throws -> VerifiedStream where S.Element == Data {
        let result = try await GMEnvelope.processAsync(reader(source), with: identity.credential, cipher: cipher.method,
                                                       policy: (signers, anchors, [], Date(), true), export: exportContent)
        try await revocation.check(result.signers.map { $0.path.map { SecCertificateCopyData($0) as Data } })
        try Task.checkCancellation()
        return VerifiedStream(result)
    }
}

// Contextual overloads keep callers that explicitly require a standard
// AsyncThrowingStream source-compatible. Inferred results use ContentStream.
extension PDFGMEnvelope {
    public static func chunks<S: AsyncSequence>(of bytes: sending S, as type: ByteStream.Type = ByteStream.self) -> ByteStream where S.Element == UInt8 {
        let result: ContentStream = chunks(of: bytes)
        return result.throwingStream
    }

    public static func seal<S: AsyncSequence>(_ source: sending S, for certificates: [SecCertificate],
                                             cipher: Cipher = .sm4GCM, contentLength: Int? = nil,
                                             as type: ByteStream.Type = ByteStream.self,
                                              isolation: isolated (any Actor)? = #isolation)
        async throws -> ByteStream where S.Element == Data {
        let result: ContentStream = try await seal(source, for: certificates, cipher: cipher, contentLength: contentLength)
        return result.throwingStream
    }

    public static func open<S: AsyncSequence>(_ source: sending S, with identity: PDFRecipientIdentity,
                                             cipher: Cipher = .sm4GCM, as type: ByteStream.Type = ByteStream.self,
                                              isolation: isolated (any Actor)? = #isolation)
        async throws -> ByteStream where S.Element == Data {
        let result: ContentStream = try await open(source, with: identity, cipher: cipher)
        return result.throwingStream
    }

    public static func sign<S: AsyncSequence>(_ source: sending S, using signer: PDFSM2Signer,
                                             detached: Bool = false, as type: ByteStream.Type = ByteStream.self,
                                              isolation: isolated (any Actor)? = #isolation)
        async throws -> ByteStream where S.Element == Data {
        let result: ContentStream = try await sign(source, using: signer, detached: detached)
        return result.throwingStream
    }

    public static func sign<S: AsyncSequence>(_ source: sending S, options: SigningOptions,
                                             detached: Bool = false, as type: ByteStream.Type = ByteStream.self,
                                              isolation: isolated (any Actor)? = #isolation)
        async throws -> ByteStream where S.Element == Data {
        let result: ContentStream = try await sign(source, options: options, detached: detached)
        return result.throwingStream
    }

    public static func signAndSeal<S: AsyncSequence>(_ source: sending S, using signer: PDFSM2Signer,
                                                    for certificates: [SecCertificate], cipher: Cipher = .sm4GCM,
                                                    as type: ByteStream.Type = ByteStream.self,
                                                     isolation: isolated (any Actor)? = #isolation)
        async throws -> ByteStream where S.Element == Data {
        let result: ContentStream = try await signAndSeal(source, using: signer, for: certificates, cipher: cipher)
        return result.throwingStream
    }

    public static func signAndSeal<S: AsyncSequence>(_ source: sending S, options: SigningOptions,
                                                    for certificates: [SecCertificate], cipher: Cipher = .sm4GCM,
                                                    as type: ByteStream.Type = ByteStream.self,
                                                     isolation: isolated (any Actor)? = #isolation)
        async throws -> ByteStream where S.Element == Data {
        let result: ContentStream = try await signAndSeal(source, options: options, for: certificates, cipher: cipher)
        return result.throwingStream
    }
}
