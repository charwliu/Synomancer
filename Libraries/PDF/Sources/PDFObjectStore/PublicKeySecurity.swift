import CryptoKit
import Foundation

/// Preserve the complete ordered recipient list, including recipients other
/// than the authenticated identity. The private key never leaves Security.
struct PublicKeySecurity {
    let dictionary: Data
    let key: Data
    let permissions: Int32
    let metadata: Bool

    init(_ fields: PDFDictionary, filters: PDFCryptFilters, recipient: PDFRecipient) throws {
        guard fields["Filter"]?.name == "Adobe.PubSec", fields["SubFilter"]?.name == "adbe.pkcs7.s5",
              let cf = fields["CF"]?.dictionary, cf.count == 1, let (name, value) = cf.first,
              let spec = value.dictionary, let version = fields["V"]?.integer,
              (version == 5 && spec["CFM"]?.name == "AESV3") || (version == 4 && spec["CFM"]?.name == "AESV2"),
              fields["KDFSalt"] == nil, fields["Recipients"] == nil,
              let recipients = spec["Recipients"] else { throw PDFObjectError.unsupported }
        let embedded = filters.attachmentName != nil
        guard embedded || (fields["StmF"]?.name == name && fields["StrF"]?.name == name &&
                           (fields["EFF"] == nil || fields["EFF"]?.name == name)) else {
            throw PDFObjectError.unsupported
        }
        // The writer renumbers objects. Only direct security dictionaries
        // may be reused verbatim, never references into the previous file.
        func direct(_ item: PDFValue) -> Bool {
            switch item.kind {
            case .reference: return false
            case .array(let values): return values.allSatisfy(direct)
            case .dictionary(let d): return d.values.allSatisfy(direct)
            default: return true
            }
        }
        guard fields.values.allSatisfy(direct) else { throw PDFObjectError.unsupported }
        dictionary = try PDFObjectStore.encode(fields, replacing: [:])
        metadata = filters.metadata
        let entries = recipients.array ?? [recipients]
        guard (1...128).contains(entries.count) else { throw PDFObjectError.limit }
        var material = Data()
        var grant: Data?
        for entry in entries {
            try Task.checkCancellation()
            let bytes = try entry.stringBytes(limit: 2 << 20)
            guard material.count + bytes.count <= 8 << 20 else { throw PDFObjectError.limit }
            if let result = try recipient.open(bytes) {
                guard grant == nil else { throw PDFObjectError.unsupported }
                grant = result
            }
            material.append(bytes)
        }
        guard let grant, grant.count == (embedded ? 20 : 24) else { throw PDFObjectError.protectedDocument }
        let rights = embedded ? UInt32.max : grant.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard rights & 0x1000 != 0 else { throw PDFObjectError.unsupported }
        permissions = Int32(bitPattern: rights)
        material.insert(contentsOf: grant.prefix(20), at: 0)
        if !metadata && !embedded { material.append(contentsOf: [255, 255, 255, 255]) }
        key = version == 5 ? Data(SHA256.hash(data: material)) : Data(Insecure.SHA1.hash(data: material).prefix(16))
    }

    func objectKey(_ ref: PDFObjectReference) throws -> Data {
        if key.count == 32 { return key }
        return try LegacySecurity.objectKey(key, at: ref, aes: true)
    }
}
