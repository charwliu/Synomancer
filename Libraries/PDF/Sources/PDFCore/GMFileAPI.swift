import Foundation
import PDFObjectStore
import Security

extension PDFGMEnvelope {
    /// File operations use local URLs and replace the destination atomically.
    /// Signed writes and authenticated reads need temporary disk space.
    public static func seal(_ source: URL, to destination: URL, for certificates: [SecCertificate],
                            cipher: Cipher = .sm4GCM) throws {
        try GMEnvelope.write(source, to: destination, recipients: certificates, cipher: cipher.method, signing: nil)
    }

    public static func open(_ source: URL, to destination: URL, with identity: PDFRecipientIdentity,
                            cipher: Cipher = .sm4GCM) throws {
        let result = try GMEnvelope.process(source, with: identity.credential, cipher: cipher.method, policy: nil)
        try result.write(to: destination)
    }

    public static func sign(_ source: URL, to destination: URL, using signer: PDFSM2Signer,
                            detached: Bool = false) throws {
        try sign(source, to: destination, options: .init(signers: [.init(signer)]), detached: detached)
    }

    public static func sign(_ source: URL, to destination: URL, options: SigningOptions,
                            detached: Bool = false) throws {
        try GMEnvelope.write(source, to: destination, signing: options.value, detached: detached)
    }

    public static func signAndSeal(_ source: URL, to destination: URL, using signer: PDFSM2Signer,
                                   for certificates: [SecCertificate], cipher: Cipher = .sm4GCM) throws {
        try signAndSeal(source, to: destination, options: .init(signers: [.init(signer)]),
                        for: certificates, cipher: cipher)
    }

    public static func signAndSeal(_ source: URL, to destination: URL, options: SigningOptions,
                                   for certificates: [SecCertificate], cipher: Cipher = .sm4GCM) throws {
        try GMEnvelope.write(source, to: destination, recipients: certificates, cipher: cipher.method, signing: options.value)
    }

    private static func finish(_ result: GMEnvelope.FileResult, to destination: URL?) throws -> [SignerInfo] {
        try result.write(to: destination)
        return result.signers.map(SignerInfo.init)
    }

    /// Omit the destination to check signatures without exporting the content.
    @discardableResult
    public static func verify(_ source: URL, to destination: URL? = nil, policy: VerificationPolicy,
                              detachedContent: URL? = nil) throws -> [SignerInfo] {
        try finish(GMEnvelope.process(source, policy: policy.value, detached: detachedContent, export: destination != nil), to: destination)
    }

    @discardableResult
    public static func verify(_ source: URL, to destination: URL? = nil, certificate: SecCertificate,
                              detachedContent: URL? = nil) throws -> [SignerInfo] {
        try verify(source, to: destination, policy: .pinned([certificate]), detachedContent: detachedContent)
    }

    @discardableResult
    public static func openAndVerify(_ source: URL, to destination: URL? = nil, with identity: PDFRecipientIdentity,
                                     policy: VerificationPolicy, cipher: Cipher = .sm4GCM) throws -> [SignerInfo] {
        try finish(GMEnvelope.process(source, with: identity.credential, cipher: cipher.method, policy: policy.value, export: destination != nil),
                   to: destination)
    }

    @discardableResult
    public static func openAndVerify(_ source: URL, to destination: URL? = nil, with identity: PDFRecipientIdentity,
                                     certificate: SecCertificate, cipher: Cipher = .sm4GCM) throws -> [SignerInfo] {
        try openAndVerify(source, to: destination, with: identity, policy: .pinned([certificate]), cipher: cipher)
    }

    @discardableResult
    public static func verify(_ source: URL, to destination: URL? = nil, signers: [SecCertificate],
                              anchors: [SecCertificate], revocation: RevocationService, detachedContent: URL? = nil,
                              isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        let result = try GMEnvelope.process(source, policy: (signers, anchors, [], Date(), true), detached: detachedContent, export: destination != nil)
        try await revocation.check(result.signers.map { $0.path.map { SecCertificateCopyData($0) as Data } })
        return try finish(result, to: destination)
    }

    @discardableResult
    public static func openAndVerify(_ source: URL, to destination: URL? = nil, with identity: PDFRecipientIdentity,
                                     signers: [SecCertificate], anchors: [SecCertificate], revocation: RevocationService,
                                     cipher: Cipher = .sm4GCM,
                                     isolation: isolated (any Actor)? = #isolation) async throws -> [SignerInfo] {
        let result = try GMEnvelope.process(source, with: identity.credential, cipher: cipher.method,
                                            policy: (signers, anchors, [], Date(), true), export: destination != nil)
        try await revocation.check(result.signers.map { $0.path.map { SecCertificateCopyData($0) as Data } })
        return try finish(result, to: destination)
    }
}
