import CoreGraphics
import Foundation
import PDFObjectStore
import Security

/// A certificate and its document permissions. With no explicit mask the
/// recipient can also manage encryption. A mask always grants reader access only.
public struct PDFEncryptionRecipient {
    public let certificate: SecCertificate
    public let permissions: PDFAccessPermissions?

    public init(certificate: SecCertificate, permissions: PDFAccessPermissions? = nil) {
        self.certificate = certificate
        self.permissions = permissions
    }
}

/// Sign a new authenticated export with a caller-supplied identity.
public struct PDFMACSigner {
    public let identity: SecIdentity
    public init(identity: SecIdentity) { self.identity = identity }
}

/// SM2 signing credential. The input is unencrypted DER PKCS#8.
public struct PDFSM2Signer {
    fileprivate let key: PDFSM2Key

    public init?(certificate: SecCertificate, privateKeyPKCS8: Data) {
        guard let key = try? PDFSM2Key(certificate: certificate, privateKeyPKCS8: privateKeyPKCS8) else { return nil }
        self.key = key
    }

    /// Checks the full PDF byte range and signer certificate. Certificate trust,
    /// revocation and any PDF MAC are separate checks.
    public static func verify(_ data: Data, certificate: SecCertificate) -> Bool {
        (try? PDFSM2Key.verify(data, certificate: certificate)) != nil
    }
}

/// Standalone GB/T 35275 DER containers. Preserves the exact enclosed bytes, including
/// existing signatures. Does not interpret PDF permissions or edit the document.
public enum PDFGMEnvelope {
    /// OID strings map to complete DER values, not just the value octets.
    /// These attributes are never authenticated by the signer's signature.
    public typealias UnsignedAttributes = [String: [Data]]

    public struct Signer {
        fileprivate let value: GMEnvelope.Signer

        public init(_ signer: PDFSM2Signer, unsignedAttributes: UnsignedAttributes = [:]) {
            value = (signer.key, unsignedAttributes)
        }
    }

    public struct SigningOptions {
        let value: GMEnvelope.Signing

        /// Provide intermediate certificates once even when signers share a chain.
        public init(signers: [Signer], certificates: [SecCertificate] = [], crls: [Data] = []) {
            value = (signers.map(\.value), certificates, crls)
        }
    }

    public enum VerificationPolicy {
        /// Exact signer set, without chain or revocation checks.
        case pinned([SecCertificate])
        /// Exact signer set plus offline path and full CRL checks. An explicit
        /// CRL collection replaces the embedded collection.
        case trusted(signers: [SecCertificate], anchors: [SecCertificate], crls: [Data] = [], date: Date? = nil)

        var value: GMEnvelope.Policy {
            switch self {
            case .pinned(let signers): return (signers, nil, [], Date(), false)
            case let .trusted(signers, anchors, crls, date): return (signers, anchors, crls, date ?? Date(), false)
            }
        }
    }

    public struct SignerInfo {
        public let certificate: SecCertificate
        /// Leaf through trust anchor. Empty for signature-only verification.
        public let verifiedChain: [SecCertificate]
        public let unsignedAttributes: UnsignedAttributes

        init(_ info: GMEnvelope.SignerInfo) {
            certificate = info.certificate
            verifiedChain = info.path
            unsignedAttributes = info.attributes
        }
    }

    public struct VerifiedContent {
        public let data: Data
        public let signers: [SignerInfo]

        init(_ result: GMEnvelope.Result) {
            data = result.data
            signers = result.signers.map(SignerInfo.init)
        }
    }

    public enum Cipher: Sendable {
        case sm4GCM
        /// CBC without a signature does not authenticate the plaintext.
        case sm4CBC

        var method: GMEnvelope.Cipher { self == .sm4GCM ? .sm4GCM : .sm4CBC }
    }

    public static func seal(_ data: Data, for certificates: [SecCertificate]) throws -> Data {
        try seal(data, for: certificates, cipher: .sm4GCM)
    }

    public static func seal(_ data: Data, for certificates: [SecCertificate], cipher: Cipher) throws -> Data {
        try GMEnvelope.seal(data, for: certificates, cipher: cipher.method)
    }

    public static func open(_ data: Data, with identity: PDFRecipientIdentity) throws -> Data {
        try open(data, with: identity, cipher: .sm4GCM)
    }

    public static func open(_ data: Data, with identity: PDFRecipientIdentity, cipher: Cipher) throws -> Data {
        try read(data, with: identity, cipher: cipher, policy: nil).data
    }

    public static func sign(_ data: Data, using signer: PDFSM2Signer, detached: Bool = false) throws -> Data {
        try sign(data, options: SigningOptions(signers: [Signer(signer)]), detached: detached)
    }

    public static func sign(_ data: Data, options: SigningOptions, detached: Bool = false) throws -> Data {
        try GMEnvelope.sign(data, using: options.value, detached: detached)
    }

    /// Supply the exact original bytes only for detached SignedData.
    public static func verify(_ data: Data, certificate: SecCertificate, detachedContent: Data? = nil) throws -> Data {
        try verify(data, policy: .pinned([certificate]), detachedContent: detachedContent).data
    }

    public static func verify(_ data: Data, policy: VerificationPolicy,
                              detachedContent: Data? = nil) throws -> VerifiedContent {
        try VerifiedContent(GMEnvelope.verify(data, policy: policy.value, detachedContent: detachedContent))
    }

    public static func signAndSeal(_ data: Data, using signer: PDFSM2Signer, for certificates: [SecCertificate],
                                   cipher: Cipher = .sm4GCM) throws -> Data {
        try signAndSeal(data, options: SigningOptions(signers: [Signer(signer)]), for: certificates, cipher: cipher)
    }

    public static func signAndSeal(_ data: Data, options: SigningOptions, for certificates: [SecCertificate],
                                   cipher: Cipher = .sm4GCM) throws -> Data {
        try GMEnvelope.seal(data, for: certificates, cipher: cipher.method, signing: options.value)
    }

    /// Returns content only after checking the expected signer certificate.
    public static func openAndVerify(_ data: Data, with identity: PDFRecipientIdentity, certificate: SecCertificate,
                                     cipher: Cipher = .sm4GCM) throws -> Data {
        try openAndVerify(data, with: identity, policy: .pinned([certificate]), cipher: cipher).data
    }

    public static func openAndVerify(_ data: Data, with identity: PDFRecipientIdentity, policy: VerificationPolicy,
                                     cipher: Cipher = .sm4GCM) throws -> VerifiedContent {
        try read(data, with: identity, cipher: cipher, policy: policy)
    }

    private static func read(_ data: Data, with identity: PDFRecipientIdentity, cipher: Cipher,
                             policy: VerificationPolicy?) throws -> VerifiedContent {
        if let result = try? GMEnvelope.read(data, with: identity.credential, cipher: cipher.method,
                                             policy: policy?.value) {
            return VerifiedContent(result)
        }
        throw PDFUnsupported("GM envelope authentication")
    }
}

extension PDFDocumentWriteOption {
    /// PDFSM2Signer for a detached signature on a plain or authenticated PDF.
    public static let sm2SignerOption = Self(rawValue: "PDFCoreSM2Signer")
    /// True with recipientsOption selects PDFCore's private SM4-GCM security handler.
    public static let sm4EncryptionOption = Self(rawValue: "PDFCoreSM4Encryption")
    public static let macSignerOption = Self(rawValue: "PDFCoreMACSigner")
    /// Maps PDF crypt filter names (without the slash) to new recipient lists.
    public static let filterRecipientsOption = Self(rawValue: "PDFCoreFilterRecipients")
    public static let additionalFilterRecipientsOption = Self(rawValue: "PDFCoreAdditionalFilterRecipients")
    /// Require standalone authentication on an AES-256 R6 password export.
    public static let requiresMACOption = Self(rawValue: "PDFCoreRequiresMAC")
    /// Create or replace the complete list, rotating the encryption material.
    public static let recipientsOption = Self(rawValue: "PDFCoreRecipients")
    /// Retain all existing CMS envelopes and append additional recipients.
    public static let additionalRecipientsOption = Self(rawValue: "PDFCoreAdditionalRecipients")
}

struct PDFWriteOptions {
    var burn = false
    private var sm2: PDFSM2Signer?
    private var sm4 = false
    private var signer: PDFMACSigner?
    private var recipients: [PDFEncryptionRecipient]?
    private var filters: [String: [PDFEncryptionRecipient]]?
    private var append = false
    private var requireMAC = false
    private var user: String?
    private var owner: String?
    private var permissions: UInt?

    init(_ options: [AnyHashable: Any]) throws {
        var seen = Set<String>()
        for (key, value) in options {
            guard let name = (key.base as? PDFDocumentWriteOption)?.rawValue ?? key.base as? String,
                  seen.insert(name).inserted else { throw PDFUnsupported("document write option") }
            let option = PDFDocumentWriteOption(rawValue: name)
            switch option {
            case .sm2SignerOption:
                guard let value = value as? PDFSM2Signer else { throw PDFUnsupported("SM2 signer") }
                sm2 = value
            case .sm4EncryptionOption:
                guard let flag = value as? Bool, flag else { throw PDFUnsupported("SM4 option") }
                sm4 = true
            case .macSignerOption:
                guard let value = value as? PDFMACSigner else { throw PDFUnsupported("signature identity") }
                signer = value
            case .filterRecipientsOption, .additionalFilterRecipientsOption:
                guard filters == nil, let changes = value as? [String: [PDFEncryptionRecipient]],
                      (1...32).contains(changes.count) else { throw PDFUnsupported("filter recipients") }
                filters = changes
                append = option == .additionalFilterRecipientsOption
            case .requiresMACOption:
                guard let flag = value as? Bool, flag else { throw PDFUnsupported("MAC option") }
                requireMAC = true
            case .recipientsOption, .additionalRecipientsOption:
                guard recipients == nil, let list = value as? [PDFEncryptionRecipient],
                      (1...128).contains(list.count) else { throw PDFUnsupported("recipients") }
                recipients = list
                append = option == .additionalRecipientsOption
            case .userPasswordOption, .ownerPasswordOption:
                guard let text = value as? String else { throw PDFUnsupported("password option") }
                if option == .userPasswordOption { user = text } else { owner = text }
            case .accessPermissionsOption:
                if let mask = value as? PDFAccessPermissions {
                    permissions = mask.rawValue
                } else if let mask = value as? CGPDFAccessPermissions {
                    permissions = UInt(mask.rawValue)
                } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                    permissions = UInt(exactly: number)
                }
                guard let permissions, permissions <= 0xff else { throw PDFUnsupported("permission option") }
            case .burnInAnnotationsOption, .saveTextFromOCROption, .saveImagesAsJPEGOption, .optimizeImagesForScreenOption:
                guard let flag = value as? NSNumber, flag == 0 || flag == 1 else { throw PDFUnsupported("flag option") }
                if option == .burnInAnnotationsOption { burn = flag.boolValue }
                else if flag.boolValue { throw PDFUnsupported("document export option") }
            default: throw PDFUnsupported("document write option")
            }
        }
    }

    func protection(reusing current: PDFProtection?) throws -> PDFProtection? {
        guard !sm4 || (recipients != nil && !append), signer == nil || sm2 == nil else {
            throw PDFUnsupported("conflicting security options")
        }
        let security = try policy(reusing: current)
        if let sm2 {
            if let security { return try security.signing(with: sm2.key) }
            return .signedCopy(sm2.key)
        }
        guard let signer else { return security }
        guard let security else { throw PDFUnsupported("signing requires encryption") }
        return try security.signing(with: signer.identity)
    }

    private func policy(reusing current: PDFProtection?) throws -> PDFProtection? {
        func entries(_ list: [PDFEncryptionRecipient]) throws -> [(SecCertificate, Int32)] {
            guard (1...128).contains(list.count) else { throw PDFUnsupported("recipient count") }
            return try list.map { item -> (SecCertificate, Int32) in
                guard let mask = item.permissions?.rawValue else { return (item.certificate, -1) }
                guard mask <= 255 else { throw PDFUnsupported("recipient permissions") }
                return (item.certificate, Self.flags(mask) | 1)
            }
        }
        if let filters {
            guard let current, recipients == nil, user == nil, owner == nil, permissions == nil, !requireMAC
            else { throw PDFUnsupported("mixed filter policy") }
            return try current.changingRecipients(filters.mapValues(entries), append: append)
        }
        if let recipients {
            guard user == nil, owner == nil, permissions == nil, !requireMAC else { throw PDFUnsupported("mixed protection") }
            return try PDFProtection.publicKey(entries(recipients), current: current, append: append, sm4: sm4)
        }
        if user == nil && owner == nil && permissions == nil {
            guard requireMAC else { return current }
            guard let current else { throw PDFUnsupported("MAC requires encryption") }
            return try current.requiringMAC()
        }
        guard current?.isPublicKey != true else { throw PDFUnsupported("recipient policy change") }
        let flags = Self.flags(permissions ?? 0xff)
        let result = try passwordProtection(current, flags: flags)
        return try requireMAC || current?.hasMAC == true ? result.requiringMAC() : result
    }

    private static func flags(_ mask: UInt) -> Int32 {
        // The SDK's compact bits differ from Table 22 in ISO 32000-2.
        // High-quality printing requires both print bits. Other rights are
        // independent, in particular filling forms does not allow comments.
        var flags = Int32(-3904)
        let grants: [(PDFAccessPermissions, Int32)] = [
            (.allowsLowQualityPrinting, 4), (.allowsHighQualityPrinting, 4 | 2048),
            (.allowsDocumentChanges, 8), (.allowsDocumentAssembly, 1024),
            (.allowsContentCopying, 16), (.allowsContentAccessibility, 512),
            (.allowsCommenting, 32), (.allowsFormFieldEntry, 256)
        ]
        for (permission, value) in grants where mask & permission.rawValue != 0 { flags |= value }
        return flags
    }

    private func passwordProtection(_ current: PDFProtection?, flags: Int32) throws -> PDFProtection {
        var flags = flags
        if user == nil && owner == nil {
            guard let current else { throw PDFUnsupported("permissions without password") }
            return current.withPermissions(flags)
        }
        // Replacing owner credentials must not silently clear the opening
        // password or discard existing restrictions. An explicit "" permits
        // opening without a password while retaining owner protection.
        if current != nil {
            guard user != nil, owner != nil else { throw PDFUnsupported("incomplete password change") }
            if permissions == nil, let current { flags = current.permissions }
        }
        return try PDFProtection(user: user, owner: owner, permissions: flags).retainingScope(of: current)
    }
}
