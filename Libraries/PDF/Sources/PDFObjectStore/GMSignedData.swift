import Foundation
import Security

extension GMEnvelope {
    enum Kind: UInt8 { case signed = 2, enveloped = 3, combined = 4 }

    static func wrap(_ fields: Data, as kind: Kind) -> Data {
        let body = DER.seq(SignedMAC.version + fields)
        return DER.seq(DER.oid(prefix + [kind.rawValue]) + DER.field(160, body))
    }

    static func unwrap(_ data: Data, as kind: Kind) throws -> DER {
        guard data.count <= (517 << 20) else { throw PDFObjectError.limit }
        var der = DER(bytes: data)
        var info = try der.sequence()
        try info.expect(6, prefix + [kind.rawValue])
        var explicit = try info.sequence(160)
        var body = try explicit.sequence()
        try body.expect(2, [1])
        guard der.bytes.isEmpty, info.bytes.isEmpty, explicit.bytes.isEmpty else { throw PDFObjectError.invalid }
        return body
    }

    private static let sm3 = DER.oid([42, 129, 28, 207, 85, 1, 131, 17])
    private static let sm2 = DER.oid([42, 129, 28, 207, 85, 1, 130, 45, 1])
    private static let null = Data([5, 0])
    static let digests = DER.field(49, DER.seq(sm3 + null))

    private static func algorithm(_ input: inout DER, _ oid: Data) throws {
        let value = try input.take(48)
        guard value == oid || value == oid + null else { throw PDFObjectError.unsupported }
    }

    static func checkDigests(_ body: inout DER) throws {
        var set = try body.sequence(49)
        try algorithm(&set, sm3)
        guard set.bytes.isEmpty else { throw PDFObjectError.unsupported }
    }

    static func signature(_ data: Data, signer: PDFSM2Key, attributes: Bool) throws -> Data {
        let cert = SecCertificateCopyData(signer.certificate) as Data
        var info = try SignedMAC.version + DER.identifier(signer.certificate) + DER.seq(sm3 + null)
        let message: Data
        if attributes {
            let hash = try digest(data, gap: data.startIndex..<data.startIndex)
            let attrs = SignedMAC.attribute(Data(SignedMAC.attrsPrefix + [3]), DER.oid(prefix + [1]))
                + SignedMAC.attribute(Data(SignedMAC.attrsPrefix + [4]), DER.octets(hash))
            info.append(DER.field(160, attrs))
            message = DER.field(49, attrs)
        } else {
            message = data
        }
        info.append(DER.seq(sm2 + null))
        info.append(try DER.octets(signer.key.sm2(message)))
        return DER.field(160, cert) + DER.field(49, DER.seq(info))
    }

    // SignedData may sign the content directly or bind it through signed
    // attributes. SignedAndEnvelopedData signs the original plaintext directly.
    private static func signedMessage(_ attrs: Data, content: Data) throws -> Data {
        guard attrs.count <= 65536 else { throw PDFObjectError.limit }
        var fields = DER(bytes: attrs)
        var values = [Data: Data]()
        var previous = Data()
        while !fields.bytes.isEmpty {
            var attr = try fields.sequence()
            let encoded = DER.seq(attr.bytes)
            let oid = try attr.take(6)
            guard previous.lexicographicallyPrecedes(encoded), values[oid] == nil, values.count < 128
            else { throw PDFObjectError.invalid }
            previous = encoded
            values[oid] = try attr.take(49)
            guard attr.bytes.isEmpty else { throw PDFObjectError.invalid }
        }
        let hash = try digest(content, gap: content.startIndex..<content.startIndex)
        guard values[Data(SignedMAC.attrsPrefix + [3])] == DER.oid(prefix + [1]),
              values[Data(SignedMAC.attrsPrefix + [4])] == DER.octets(hash)
        else { throw PDFObjectError.protectedDocument }
        return DER.field(49, attrs)
    }

    static func checkSignature(_ body: inout DER, data: Data, pinned: SecCertificate,
                               allowAttributes: Bool) throws {
        if body.bytes.first == 160 {
            var certs = try body.sequence(160)
            guard certs.bytes.count <= 2 << 20 else { throw PDFObjectError.limit }
            var found = false
            var count = 0
            while !certs.bytes.isEmpty {
                count += 1
                guard count <= 32, let cert = try SecCertificateCreateWithData(nil, DER.seq(certs.take(48)) as CFData)
                else { throw PDFObjectError.invalid }
                if try DER.identifier(cert) == DER.identifier(pinned) {
                    guard !found, CFEqual(cert, pinned) else { throw PDFObjectError.protectedDocument }
                    found = true
                }
            }
            guard found else { throw PDFObjectError.protectedDocument }
        }
        var signers = try body.sequence(49)
        var signer = try signers.sequence()
        try signer.expect(2, [1])
        guard try DER.seq(signer.take(48)) == DER.identifier(pinned),
              let key = try ExtendedKey.publicKey(pinned), key.isSM2 else { throw PDFObjectError.protectedDocument }
        try algorithm(&signer, sm3)
        let message: Data
        if allowAttributes && signer.bytes.first == 160 {
            message = try signedMessage(signer.take(160), content: data)
        } else {
            message = data
        }
        try algorithm(&signer, sm2)
        let value = try signer.take(4)
        guard body.bytes.isEmpty, signers.bytes.isEmpty, signer.bytes.isEmpty, (1...80).contains(value.count)
        else { throw PDFObjectError.invalid }
        _ = try key.sm2(message, verifying: value)
    }

    package static func sign(_ data: Data, using signer: PDFSM2Key, detached: Bool) throws -> Data {
        guard data.count <= 512 << 20 else { throw PDFObjectError.limit }
        let payload = detached ? Data() : DER.field(160, DER.octets(data))
        let content = DER.seq(DER.oid(prefix + [1]) + payload)
        let tail = try signature(data, signer: signer, attributes: true)
        return wrap(digests + content + tail, as: .signed)
    }

    package static func verify(_ data: Data, certificate: SecCertificate, detachedContent: Data?) throws -> Data {
        var body = try unwrap(data, as: .signed)
        try checkDigests(&body)
        var content = try body.sequence()
        try content.expect(6, prefix + [1])
        let payload: Data
        if let detachedContent {
            payload = detachedContent
        } else {
            var explicit = try content.sequence(160)
            payload = try explicit.take(4)
            guard explicit.bytes.isEmpty else { throw PDFObjectError.invalid }
        }
        guard content.bytes.isEmpty, payload.count <= 512 << 20 else { throw PDFObjectError.invalid }
        try checkSignature(&body, data: payload, pinned: certificate, allowAttributes: true)
        return Data(payload)
    }
}
