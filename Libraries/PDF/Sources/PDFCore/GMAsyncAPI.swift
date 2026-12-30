import Foundation
import PDFObjectStore
import Security

extension PDFGMEnvelope {
    /// Return at most the requested byte count. Suspend for availability
    /// and return empty data only at EOF. The caller owns the transport.
    public typealias AsyncRead = @Sendable (Int) async throws -> Data
    /// Suspend until the entire chunk has been accepted. Throw on failure.
    public typealias AsyncWrite = @Sendable (Data) async throws -> Void

    public static func seal(_ source: @escaping AsyncRead, to destination: AsyncWrite, for certificates: [SecCertificate],
                            cipher: Cipher = .sm4GCM, contentLength: Int? = nil,
                            isolation: isolated (any Actor)? = #isolation) async throws {
        try await GMEnvelope.writeAsync(source, to: destination, recipients: certificates, cipher: cipher.method,
                                         signing: nil, contentLength: contentLength)
    }

    public static func open(_ source: @escaping AsyncRead, to destination: @escaping AsyncWrite, with identity: PDFRecipientIdentity,
                            cipher: Cipher = .sm4GCM,
                            isolation: isolated (any Actor)? = #isolation) async throws {
        let result = try await GMEnvelope.processAsync(source, with: identity.credential, cipher: cipher.method, policy: nil, export: true)
        try await result.writeAsync(to: destination)
    }

    public static func sign(_ source: @escaping AsyncRead, to destination: AsyncWrite, using signer: PDFSM2Signer,
                            detached: Bool = false,
                            isolation: isolated (any Actor)? = #isolation) async throws {
        try await sign(source, to: destination, options: .init(signers: [.init(signer)]), detached: detached)
    }

    public static func sign(_ source: @escaping AsyncRead, to destination: AsyncWrite, options: SigningOptions,
                            detached: Bool = false,
                            isolation: isolated (any Actor)? = #isolation) async throws {
        try await GMEnvelope.writeAsync(source, to: destination, signing: options.value, detached: detached)
    }

    public static func signAndSeal(_ source: @escaping AsyncRead, to destination: AsyncWrite, using signer: PDFSM2Signer,
                                   for certificates: [SecCertificate], cipher: Cipher = .sm4GCM,
                                   isolation: isolated (any Actor)? = #isolation) async throws {
        try await signAndSeal(source, to: destination, options: .init(signers: [.init(signer)]),
                              for: certificates, cipher: cipher)
    }

    public static func signAndSeal(_ source: @escaping AsyncRead, to destination: AsyncWrite, options: SigningOptions,
                                   for certificates: [SecCertificate], cipher: Cipher = .sm4GCM,
                                   isolation: isolated (any Actor)? = #isolation) async throws {
        try await GMEnvelope.writeAsync(source, to: destination, recipients: certificates, cipher: cipher.method, signing: options.value)
    }

    private static func finish(_ result: GMEnvelope.AsyncResult, to destination: AsyncWrite?,
                               isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        try await result.writeAsync(to: destination)
        return result.signers.map(SignerInfo.init)
    }

    /// Omit the destination to check signatures without exporting the content.
    @discardableResult
    public static func verify(_ source: @escaping AsyncRead, to destination: AsyncWrite? = nil, policy: VerificationPolicy,
                              detachedContent: AsyncRead? = nil,
                              isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        let result = try await GMEnvelope.processAsync(source, policy: policy.value, detached: detachedContent,
                                                       export: destination != nil)
        return try await finish(result, to: destination)
    }

    @discardableResult
    public static func verify(_ source: @escaping AsyncRead, to destination: AsyncWrite? = nil, certificate: SecCertificate,
                              detachedContent: AsyncRead? = nil,
                              isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        try await verify(source, to: destination, policy: .pinned([certificate]), detachedContent: detachedContent)
    }

    @discardableResult
    public static func openAndVerify(_ source: @escaping AsyncRead, to destination: AsyncWrite? = nil, with identity: PDFRecipientIdentity,
                                     policy: VerificationPolicy, cipher: Cipher = .sm4GCM,
                                     isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        let result = try await GMEnvelope.processAsync(source, with: identity.credential, cipher: cipher.method,
                                                       policy: policy.value, export: destination != nil)
        return try await finish(result, to: destination)
    }

    @discardableResult
    public static func openAndVerify(_ source: @escaping AsyncRead, to destination: AsyncWrite? = nil, with identity: PDFRecipientIdentity,
                                     certificate: SecCertificate, cipher: Cipher = .sm4GCM,
                                     isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        try await openAndVerify(source, to: destination, with: identity, policy: .pinned([certificate]), cipher: cipher)
    }

    @discardableResult
    public static func verify(_ source: @escaping AsyncRead, to destination: AsyncWrite? = nil, signers: [SecCertificate],
                              anchors: [SecCertificate], revocation: RevocationService, detachedContent: AsyncRead? = nil,
                              isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        let result = try await GMEnvelope.processAsync(source, policy: (signers, anchors, [], Date(), true),
                                                       detached: detachedContent, export: destination != nil)
        try await revocation.check(result.signers.map { $0.path.map { SecCertificateCopyData($0) as Data } })
        return try await finish(result, to: destination)
    }

    @discardableResult
    public static func openAndVerify(_ source: @escaping AsyncRead, to destination: AsyncWrite? = nil, with identity: PDFRecipientIdentity,
                                     signers: [SecCertificate], anchors: [SecCertificate], revocation: RevocationService,
                                     cipher: Cipher = .sm4GCM,
                                     isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        let result = try await GMEnvelope.processAsync(source, with: identity.credential, cipher: cipher.method,
                                                       policy: (signers, anchors, [], Date(), true), export: destination != nil)
        try await revocation.check(result.signers.map { $0.path.map { SecCertificateCopyData($0) as Data } })
        return try await finish(result, to: destination)
    }
}
