import CommonCrypto
import CryptoKit
import Foundation
import Security

/// ISO 32000-2 §7.6.4. Create R6 and preserve authorized R5 edits. Only the
/// per-file key and its wrapped representations survive the write transaction.
package struct PDFProtection {
    private let key: Data
    static var preview: Self { return Self(key: Data(), user: (Data(), Data()), owner: (Data(), Data()), permissions: 0) }
    private var revision = 6
    var selectors = [String: String]()
    enum Signer {
        case system(SecIdentity)
        case sm2(PDFSM2Key)
    }
    var signer: Signer?
    var mac: PDFMAC?
    private(set) var signatureOnly = false

    package static func signedCopy(_ identity: PDFSM2Key) -> Self {
        var result = preview
        result.signer = .sm2(identity)
        result.signatureOnly = true
        return result
    }

    package func signing(with identity: SecIdentity) throws -> Self {
        var result = try hasMAC ? self : requiringMAC()
        guard !readOnly else { throw PDFObjectError.protectedDocument }
        result.signer = .system(identity)
        return result
    }

    package func signing(with identity: PDFSM2Key) throws -> Self {
        guard !readOnly else { throw PDFObjectError.protectedDocument }
        var result = try hasMAC ? self : requiringMAC()
        result.signer = .sm2(identity)
        return result
    }

    func signedPreview() -> Self {
        var result = self
        result.readOnly = true
        return result
    }
    package var hasMAC: Bool { mac != nil }

    package func requiringMAC() throws -> Self {
        guard recipient == nil, revision == 6, !attachmentsOnly, !readOnly else { throw PDFObjectError.unsupported }
        var result = self
        result.permissions &= ~4096
        if mac == nil { result.mac = try PDFMAC(key: key, salt: Self.random(32)) }
        return result
    }
    let recipient: PublicKeySecurity?
    package var isPublicKey: Bool { recipient != nil }
    var attachmentName: String?
    package var attachmentsOnly: Bool { attachmentName != nil }
    package private(set) var readOnly = false

    init(recipient: PublicKeySecurity) {
        self.recipient = recipient
        permissions = recipient.permissions
        readOnly = permissions & 0xf3e != 0xf3e
        key = recipient.key
        userEntry = (Data(), Data())
        ownerEntry = (Data(), Data())
    }

    package func retainingScope(of prior: Self?) -> Self {
        var result = self
        result.attachmentName = prior?.attachmentName
        return result
    }
    private let userEntry: (Data, Data)
    private let ownerEntry: (Data, Data)
    package private(set) var permissions: Int32

    private init(key: Data, user: (Data, Data), owner: (Data, Data), permissions: Int32) {
        recipient = nil
        self.key = key
        userEntry = user
        ownerEntry = owner
        self.permissions = permissions
    }

    package func withPermissions(_ flags: Int32) -> Self {
        var replacement = self
        replacement.permissions = flags
        return replacement
    }

    static func random(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }) == errSecSuccess
        else { throw PDFObjectError.protectedDocument }
        return bytes
    }

    private static func password(_ text: String) throws -> Data {
        // Never truncate a supplied password or pass embedded NULs to CGPDF.
        guard text.utf8.count <= 127, text.rangeOfCharacter(from: .controlCharacters) == nil,
              text.precomposedStringWithCompatibilityMapping.utf8.elementsEqual(text.utf8)
        else { throw PDFObjectError.unsupported }
        return Data(text.utf8)
    }

    static func cipher(_ data: Data, key: Data, iv: Data, decrypt: Bool = false,
                               padding: Bool = false) throws -> Data {
        var result = Data(count: data.count + kCCBlockSizeAES128)
        var length = 0
        let status = result.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { secret in
                    iv.withUnsafeBytes { vector in
                        CCCrypt(CCOperation(decrypt ? kCCDecrypt : kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(padding ? kCCOptionPKCS7Padding : 0), secret.baseAddress, secret.count,
                                vector.baseAddress, input.baseAddress, input.count, output.baseAddress, output.count, &length)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw PDFObjectError.protectedDocument }
        result.count = length
        return result
    }

    private static let zero = Data(repeating: 0, count: 16)

    // Algorithm 2.B. The owner record is bound to the full 48-byte U entry.
    private static func derive(_ password: Data, salt: Data, user: Data) throws -> Data {
        var hash = Data(SHA256.hash(data: password + salt + user))
        var round = 0
        while true {
            try Task.checkCancellation()
            let block = password + hash + user
            var input = Data(capacity: block.count * 64)
            for _ in 0..<64 { input.append(block) }
            let encrypted = try cipher(input, key: hash.prefix(16), iv: hash.subdata(in: 16..<32))
            switch encrypted.prefix(16).reduce(0, { $0 + Int($1) }) % 3 {
            case 0: hash = Data(SHA256.hash(data: encrypted))
            case 1: hash = Data(SHA384.hash(data: encrypted))
            default: hash = Data(SHA512.hash(data: encrypted))
            }
            round += 1
            if round >= 64, Int(encrypted.last!) <= round - 32 { return hash.prefix(32) }
        }
    }

    private static func record(_ password: Data, binding: Data, key: Data) throws -> (Data, Data) {
        let validation = try random(8), wrapping = try random(8)
        let entry = try derive(password, salt: validation, user: binding) + validation + wrapping
        let wrapped = try cipher(key, key: derive(password, salt: wrapping, user: binding), iv: zero)
        return (entry, wrapped)
    }

    private static func permissionBlock(_ flags: Int32, metadata: Bool = true) -> Data {
        var word = flags.littleEndian
        var data = withUnsafeBytes(of: &word) { Data($0) }
        data.append(contentsOf: [255, 255, 255, 255])
        data.append(contentsOf: (metadata ? "Tadb" : "Fadb").utf8)
        return data
    }

    package init(user: String?, owner: String?, permissions: Int32) throws {
        let userBytes = try Self.password(user ?? "")
        let ownerBytes = try owner.map(Self.password) ?? Self.random(32)
        guard owner != nil || !userBytes.isEmpty else {
            throw PDFObjectError.unsupported
        }
        try self.init(userBytes: userBytes, ownerBytes: ownerBytes, permissions: permissions)
    }

    init(userBytes: Data, ownerBytes: Data, permissions: Int32) throws {
        guard !ownerBytes.isEmpty, ownerBytes != userBytes else { throw PDFObjectError.unsupported }
        let key = try Self.random(32)
        let u = try Self.record(userBytes, binding: Data(), key: key)
        let o = try Self.record(ownerBytes, binding: u.0, key: key)
        self.init(key: key, user: u, owner: o, permissions: permissions)
    }

    func dictionary() throws -> Data {
        if let recipient { return recipient.dictionary }
        let (u, ue) = userEntry
        let (o, oe) = ownerEntry
        // A single unpadded block with a zero IV is the specified ECB operation.
        let perms = try Self.cipher(Self.permissionBlock(permissions, metadata: !attachmentsOnly) + Self.random(4), key: key, iv: Self.zero)
        let event = attachmentsOnly ? "EFOpen" : "DocOpen"
        let scope = attachmentsOnly ? "/StmF /Identity /StrF /Identity /EFF /StdCF" : "/StmF /StdCF /StrF /StdCF"
        var fields = Data("""
            << /Filter /Standard /V 5 /Length 256 /R \(revision) /P \(permissions) /EncryptMetadata \(!attachmentsOnly)
            /CF << /StdCF << /CFM /AESV3 /Length 32 /AuthEvent /\(event) >> >>
            \(scope)
            """.utf8)
        for (name, value) in [("U", u), ("UE", ue), ("O", o), ("OE", oe), ("Perms", perms)] {
            fields.append(Data(" /\(name) ".utf8))
            fields.appendHexString(value)
        }
        if let mac {
            fields.append(Data(" /KDFSalt ".utf8))
            fields.appendHexString(mac.salt)
        }
        fields.append(Data(" >>".utf8))
        return fields
    }

    // Whole-document passwords have already passed CGPDF. EFOpen credentials
    // are checked here. Unrestricted user permissions do not imply ownership.
    static func owner(_ fields: PDFDictionary, password: PDFCredential, id: Data?) throws -> PDFOpening {
        guard fields["Filter"]?.name == "Standard", let revision = fields["R"]?.integer,
              let p = fields["P"]?.integer, let flags = Int32(exactly: p)
        else { throw PDFObjectError.unsupported }
        guard revision != 6 || flags & 4096 != 0 || fields["KDFSalt"] != nil else { throw PDFObjectError.protectedDocument }
        let metadata: Bool
        switch fields["EncryptMetadata"]?.raw {
        case nil, Data("true".utf8): metadata = true
        case Data("false".utf8): metadata = false
        default: throw PDFObjectError.invalid
        }
        let filters = try PDFCryptFilters(fields, revision: revision, metadata: metadata)
        if revision < 5, let id {
            let legacy = try LegacySecurity(fields, password: password, id: id, revision: revision,
                                            flags: flags, metadata: metadata)
            var security = legacy.output ?? Self.preview.withPermissions(flags)
            security.readOnly = legacy.output == nil
            if filters.attachmentName != nil { security.attachmentName = "StdCF" }
            return PDFOpening(output: security, filters: filters, legacy: legacy)
        }
        guard fields["V"]?.integer == 5, revision == 5 || revision == 6,
              fields["Length"]?.integer == 256
        else { throw PDFObjectError.unsupported }
        func bytes(_ key: String, _ count: Int) throws -> Data {
            guard let value = try fields[key]?.stringBytes(), value.count == count else { throw PDFObjectError.invalid }
            return value
        }
        let o = try bytes("O", 48), u = try bytes("U", 48)
        let input = try Self.password(password.text)
        func credentialHash(_ salt: Data, binding: Data) throws -> Data {
            if revision == 5 { return Data(SHA256.hash(data: input + salt + binding)) }
            return try derive(input, salt: salt, user: binding)
        }
        func matches(_ entry: Data, binding: Data) throws -> Bool {
            let expected = try credentialHash(entry.subdata(in: 32..<40), binding: binding)
            return zip(expected, entry.prefix(32)).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0
        }
        let owner = try matches(o, binding: u)
        if !owner {
            guard filters.attachmentName != nil || fields["KDFSalt"] != nil, try matches(u, binding: Data()) else {
                throw PDFObjectError.protectedDocument
            }
        }
        let wrapping = try credentialHash((owner ? o : u).suffix(8), binding: owner ? u : Data())
        let key = try cipher(bytes(owner ? "OE" : "UE", 32), key: wrapping, iv: zero, decrypt: true)
        let perms = try cipher(bytes("Perms", 16), key: key, iv: zero, decrypt: true)
        guard perms.starts(with: permissionBlock(flags, metadata: metadata)) else { throw PDFObjectError.protectedDocument }
        var result = try Self(key: key, user: (u, bytes("UE", 32)), owner: (o, bytes("OE", 32)), permissions: flags)
        if let salt = fields["KDFSalt"] {
            guard revision == 6, filters.attachmentName == nil else { throw PDFObjectError.unsupported }
            result.mac = try PDFMAC(key: key, salt: salt.stringBytes())
        }
        result.revision = revision
        result.readOnly = !owner
        if filters.attachmentName != nil { result.attachmentName = "StdCF" }
        return PDFOpening(output: result, filters: filters, legacy: nil)
    }

    static func openAES(_ input: Data, key: Data) throws -> Data {
        guard input.count >= 32, input.count.isMultiple(of: 16) else { throw PDFObjectError.invalid }
        return try cipher(input.dropFirst(16), key: key, iv: input.prefix(16), decrypt: true, padding: true)
    }

    fileprivate func open(_ input: Data) throws -> Data {
        try Self.openAES(input, key: key)
    }

    func encrypt(_ input: Data, at ref: PDFObjectReference, stream: Bool = false, type: String? = nil, explicit: String? = nil) throws -> Data {
        if signatureOnly { return input }
        if attachmentsOnly && type != "EmbeddedFile" { return input }
        if type == "Metadata", recipient?.metadata == false { return input }
        let key = try recipient?.objectKey(ref, stream: stream, type: type, explicit: explicit) ?? self.key
        if recipient?.sm4 == true { return try GMEnvelope.crypt(input, key: key.prefix(16), decrypt: false) }
        let iv = try Self.random(16)
        return try iv + Self.cipher(input, key: key, iv: iv, padding: true)
    }
}

struct PDFOpening {
    let output: PDFProtection
    let filters: PDFCryptFilters
    let legacy: LegacySecurity?
    var preview = false

    func decrypt(_ input: Data, at ref: PDFObjectReference, method: PDFCryptFilters.Method,
                 stream: Bool = false, type: String? = nil, explicit: String? = nil) throws -> Data {
        if preview && method != .identity { throw PDFObjectError.protectedDocument }
        if method != .identity, let recipient = output.recipient {
            let key = try recipient.objectKey(ref, stream: stream, type: type, explicit: explicit)
            if method == .sm4 { return try GMEnvelope.crypt(input, key: key.prefix(16), decrypt: true) }
            if method == .rc4 { return try LegacySecurity.rc4(input, key: key) }
            return try PDFProtection.openAES(input, key: key)
        }
        switch method {
        case .sm4: throw PDFObjectError.unsupported
        case .identity: return input
        case .aes256: return try output.open(input)
        case .rc4, .aes128:
            guard let legacy else { throw PDFObjectError.unsupported }
            return try legacy.open(input, at: ref, aes: method == .aes128)
        }
    }
}

extension Data {
    mutating func appendHexString(_ bytes: Data) {
        let digits = Array("0123456789ABCDEF".utf8)
        append(60)
        for byte in bytes {
            append(digits[Int(byte >> 4)])
            append(digits[Int(byte & 15)])
        }
        append(62)
    }
}
