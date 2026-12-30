import CryptoKit
import Foundation

/// ISO/TS 32004 standalone and attached, SHA-256 profile. Reconstruct the complete
/// canonical CMS token to bind the algorithms, attributes and content too.
struct PDFMAC {
    let salt: Data
    private let kek: SymmetricKey

    init(key: Data, salt: Data) throws {
        guard key.count == 32, salt.count == 32 else { throw PDFObjectError.invalid }
        self.salt = salt
        kek = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), salt: salt,
                                     info: Data("PDFMAC".utf8), outputByteCount: 32)
    }

    private static let tokenSize = 332
    private static let rangeSlot = Data(repeating: 32, count: 48)
    static var placeholder: Data {
        var result = Data("<< /MACLocation /Standalone /ByteRange [".utf8) + rangeSlot + Data("] /MAC ".utf8)
        result.appendHexString(Data(count: tokenSize))
        return result + Data(" >>".utf8)
    }

    func token(_ digest: Data, key: SymmetricKey, signature: Data? = nil) throws -> Data {
        var payload = DER.zero + DER.octets(digest)
        if let signature { payload.append(DER.field(128, Data(SHA256.hash(data: signature)))) }
        let message = DER.seq(payload)
        let contentType = DER.oid([40, 129, 250, 4, 1, 0])
        let hmac = DER.oid([42, 134, 72, 134, 247, 13, 2, 9])
        func attribute(_ id: UInt8, _ value: Data) -> Data {
            DER.seq(DER.oid([42, 134, 72, 134, 247, 13, 1, 9, id]) + DER.field(49, value))
        }
        let protection = DER.seq(DER.sha256 + DER.field(162, hmac))
        let attrs = attribute(3, contentType) + attribute(52, protection)
            + attribute(4, DER.octets(Data(SHA256.hash(data: message))))
        let tag = HMAC<SHA256>.authenticationCode(for: DER.field(49, attrs), using: key)
        let wrapped = try AES.KeyWrap.wrap(key, using: kek)
        let kdf = DER.field(160, DER.oid([40, 129, 250, 4, 1, 1]))
        let wrap = DER.seq(DER.oid(DER.aes + [45]))
        let recipient = DER.field(163, DER.zero + kdf + wrap + DER.octets(wrapped))
        let algorithms = DER.seq(hmac) + DER.field(161, DER.sha256.dropFirst(2))
        let content = DER.seq(contentType + DER.field(160, DER.octets(message)))
        let header = DER.zero + DER.field(49, recipient) + algorithms + content
        let auth = DER.seq(header + DER.field(162, attrs) + DER.octets(Data(tag)))
        return DER.seq(DER.oid([42, 134, 72, 134, 247, 13, 1, 9, 16, 1, 2]) + DER.field(160, auth))
    }

    func sign(_ data: inout Data, trailer: Int) throws {
        guard let slot = data.range(of: Self.placeholder, in: trailer..<data.count),
              let range = data.range(of: Self.rangeSlot, in: slot) else { throw PDFObjectError.invalid }
        let end = slot.upperBound - 3
        let gap = (end - 2 * Self.tokenSize - 2)..<end
        let values = Data("0 \(gap.lowerBound) \(end) \(data.count - end)".utf8)
        guard values.count <= range.count else { throw PDFObjectError.limit }
        data.replaceSubrange(range.prefix(values.count), with: values)
        var encoded = Data()
        try encoded.appendHexString(token(SignedMAC.digest(data, gap: gap), key: SymmetricKey(size: .bits256)))
        guard encoded.count == gap.count else { throw PDFObjectError.invalid }
        data.replaceSubrange(gap, with: encoded)
    }

    func verify(_ store: PDFObjectStore) throws {
        let data = store.source
        guard let auth = store.trailer["AuthCode"]?.dictionary else { throw PDFObjectError.invalid }
        let owner: PDFDictionary
        let attached: Bool
        switch auth["MACLocation"]?.name {
        case "Standalone":
            owner = auth
            attached = false
        case "AttachedToSig":
            guard let ref = auth["SigObjRef"]?.reference, !store.isPacked(ref),
                  let fields = try store.object(ref).dictionary, fields["Type"]?.name == "Sig"
            else { throw PDFObjectError.invalid }
            owner = fields
            attached = true
        default: throw PDFObjectError.unsupported
        }
        guard let mac = owner[attached ? "Contents" : "MAC"], mac.range.upperBound <= data.count,
              data[mac.range.lowerBound] == 60, owner["ByteRange"]?.array?.map(\.integer) ==
                [0, mac.range.lowerBound, mac.range.upperBound, data.count - mac.range.upperBound]
        else { throw PDFObjectError.protectedDocument }
        let bytes = try mac.stringBytes(limit: 2 << 20)
        guard mac.range.count == bytes.count * 2 + 2 else { throw PDFObjectError.invalid }
        let digest = SignedMAC.digest(data, gap: mac.range)
        let received: Data
        var signature: Data?
        if attached {
            (received, signature) = try SignedMAC.extract(bytes, data: data, gap: mac.range)
        } else { received = bytes }
        guard received.count == Self.tokenSize + (attached ? 34 : 0) else { throw PDFObjectError.invalid }
        var cms = DER(bytes: received)
        var info = try cms.sequence()
        _ = try info.take(6)
        var wrapper = try info.sequence(160)
        var body = try wrapper.sequence()
        _ = try body.take(2)
        var recipients = try body.sequence(49)
        var recipient = try recipients.sequence(163)
        _ = try recipient.take(2)
        _ = try recipient.take(160)
        _ = try recipient.take(48)
        let wrapped = try recipient.take(4)
        guard wrapped.count == 40 else { throw PDFObjectError.invalid }
        let key = try AES.KeyWrap.unwrap(Data(wrapped), using: kek)
        let expected = try token(digest, key: key, signature: signature)
        guard expected.count == received.count,
              zip(expected, received).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0
        else { throw PDFObjectError.protectedDocument }
    }
}
