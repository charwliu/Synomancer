import Foundation
import PDFObjectStore
import Security

extension PDFGMEnvelope {
    /// Blocking, forward-only streams. Streams supplied already open remain
    /// open. A failed write can leave a partial container in the destination.
    /// Pass the exact byte count to seal without buffering. When provided,
    /// only that many bytes are consumed, leaving any next frame unread.
    public static func seal(_ source: InputStream, to destination: OutputStream, for certificates: [SecCertificate],
                            cipher: Cipher = .sm4GCM, contentLength: Int? = nil) throws {
        try GMEnvelope.write(source, to: destination, recipients: certificates, cipher: cipher.method,
                             signing: nil, contentLength: contentLength)
    }

    public static func open(_ source: InputStream, to destination: OutputStream, with identity: PDFRecipientIdentity,
                            cipher: Cipher = .sm4GCM) throws {
        let result = try GMEnvelope.process(source, with: identity.credential, cipher: cipher.method, policy: nil)
        try result.write(to: destination)
    }

    public static func sign(_ source: InputStream, to destination: OutputStream, using signer: PDFSM2Signer,
                            detached: Bool = false) throws {
        try sign(source, to: destination, options: .init(signers: [.init(signer)]), detached: detached)
    }

    public static func sign(_ source: InputStream, to destination: OutputStream, options: SigningOptions,
                            detached: Bool = false) throws {
        try GMEnvelope.write(source, to: destination, signing: options.value, detached: detached)
    }

    public static func signAndSeal(_ source: InputStream, to destination: OutputStream, using signer: PDFSM2Signer,
                                   for certificates: [SecCertificate], cipher: Cipher = .sm4GCM) throws {
        try signAndSeal(source, to: destination, options: .init(signers: [.init(signer)]),
                        for: certificates, cipher: cipher)
    }

    public static func signAndSeal(_ source: InputStream, to destination: OutputStream, options: SigningOptions,
                                   for certificates: [SecCertificate], cipher: Cipher = .sm4GCM) throws {
        try GMEnvelope.write(source, to: destination, recipients: certificates, cipher: cipher.method, signing: options.value)
    }

    private static func finish(_ result: GMEnvelope.FileResult, to destination: OutputStream?) throws -> [SignerInfo] {
        try result.write(to: destination)
        return result.signers.map(SignerInfo.init)
    }

    /// Omit the destination to check signatures without exporting the content.
    @discardableResult
    public static func verify(_ source: InputStream, to destination: OutputStream? = nil, policy: VerificationPolicy,
                              detachedContent: InputStream? = nil) throws -> [SignerInfo] {
        try finish(GMEnvelope.process(source, policy: policy.value, detached: detachedContent, export: destination != nil), to: destination)
    }

    @discardableResult
    public static func verify(_ source: InputStream, to destination: OutputStream? = nil, certificate: SecCertificate,
                              detachedContent: InputStream? = nil) throws -> [SignerInfo] {
        try verify(source, to: destination, policy: .pinned([certificate]), detachedContent: detachedContent)
    }

    @discardableResult
    public static func openAndVerify(_ source: InputStream, to destination: OutputStream? = nil, with identity: PDFRecipientIdentity,
                                     policy: VerificationPolicy, cipher: Cipher = .sm4GCM) throws -> [SignerInfo] {
        try finish(GMEnvelope.process(source, with: identity.credential, cipher: cipher.method, policy: policy.value, export: destination != nil),
                   to: destination)
    }

    @discardableResult
    public static func openAndVerify(_ source: InputStream, to destination: OutputStream? = nil, with identity: PDFRecipientIdentity,
                                     certificate: SecCertificate, cipher: Cipher = .sm4GCM) throws -> [SignerInfo] {
        try openAndVerify(source, to: destination, with: identity, policy: .pinned([certificate]), cipher: cipher)
    }

    @discardableResult
    public static func verify(_ source: InputStream, to destination: OutputStream? = nil, signers: [SecCertificate],
                              anchors: [SecCertificate], revocation: RevocationService, detachedContent: InputStream? = nil,
                              isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        let result = try GMEnvelope.process(source, policy: (signers, anchors, [], Date(), true), detached: detachedContent, export: destination != nil)
        try await revocation.check(result.signers.map { $0.path.map { SecCertificateCopyData($0) as Data } })
        return try finish(result, to: destination)
    }

    @discardableResult
    public static func openAndVerify(_ source: InputStream, to destination: OutputStream? = nil, with identity: PDFRecipientIdentity,
                                     signers: [SecCertificate], anchors: [SecCertificate], revocation: RevocationService,
                                     cipher: Cipher = .sm4GCM,
                                     isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        let result = try GMEnvelope.process(source, with: identity.credential, cipher: cipher.method,
                                            policy: (signers, anchors, [], Date(), true), export: destination != nil)
        try await revocation.check(result.signers.map { $0.path.map { SecCertificateCopyData($0) as Data } })
        return try finish(result, to: destination)
    }
}
