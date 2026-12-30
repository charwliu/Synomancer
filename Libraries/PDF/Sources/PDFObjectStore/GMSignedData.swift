import Foundation
import Security

extension GMEnvelope {
    enum Kind: UInt8 { case signed = 2, enveloped = 3, combined = 4 }

    private static let containerLimit = 530 << 20

    static func wrap(_ fields: Data, as kind: Kind) throws -> Data {
        guard fields.count <= containerLimit else { throw PDFObjectError.limit }
        let body = DER.seq(SignedMAC.version + fields)
        let result = DER.seq(DER.oid(prefix + [kind.rawValue]) + DER.field(160, body))
        guard result.count <= containerLimit else { throw PDFObjectError.limit }
        return result
    }

    static func unwrap(_ data: Data, as kind: Kind) throws -> DER {
        guard data.count <= containerLimit else { throw PDFObjectError.limit }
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
        var count = 0
        repeat {
            try algorithm(&set, sm3)
            count += 1
            guard count <= 16 else { throw PDFObjectError.limit }
        } while !set.bytes.isEmpty
    }

    static func signature(_ data: Data, signing: Signing, attributes: Bool) throws -> Data {
        guard (1...16).contains(signing.signers.count), signing.certificates.count <= 32 else { throw PDFObjectError.limit }
        var certs = [Data: Data]()
        var budget = 2 << 20
        for cert in signing.signers.map({ $0.key.certificate }) + signing.certificates {
            let bytes = SecCertificateCopyData(cert) as Data
            let id = try DER.identifier(cert)
            if let old = certs[id] {
                guard old == bytes else { throw PDFObjectError.invalid }
                continue
            }
            budget -= bytes.count
            guard budget >= 0, certs.count < 32 else { throw PDFObjectError.limit }
            certs[id] = bytes
        }
        var tail = DER.field(160, sortedSet(Array(certs.values)))
        if !signing.crls.isEmpty {
            budget = containerLimit - tail.count
            for list in signing.crls {
                try Task.checkCancellation()
                budget -= list.count
                guard budget >= 0 else { throw PDFObjectError.limit }
                try checkCRL(list)
            }
            tail.append(DER.field(161, sortedSet(signing.crls)))
        }
        let message: Data
        let signed: Data
        if attributes {
            let hash = try digest(data, gap: data.startIndex..<data.startIndex)
            let attrs = SignedMAC.attribute(Data(SignedMAC.attrsPrefix + [3]), DER.oid(prefix + [1]))
                + SignedMAC.attribute(Data(SignedMAC.attrsPrefix + [4]), DER.octets(hash))
            signed = DER.field(160, attrs)
            message = DER.field(49, attrs)
        } else {
            signed = Data()
            message = data
        }
        var ids = Set<Data>()
        var infos = [Data]()
        for signer in signing.signers {
            try Task.checkCancellation()
            let id = try DER.identifier(signer.key.certificate)
            guard ids.insert(id).inserted else { throw PDFObjectError.invalid }
            var info = SignedMAC.version + id + DER.seq(sm3 + null) + signed
            info.append(DER.seq(sm2 + null))
            info.append(try DER.octets(signer.key.key.sm2(message)))
            info.append(try unsigned(signer.attributes))
            infos.append(DER.seq(info))
        }
        return tail + DER.field(49, sortedSet(infos))
    }

    // SignedData may sign the content directly or bind it through signed
    // attributes. SignedAndEnvelopedData signs the original plaintext directly.
    private static func signedMessage(_ attrs: Data, hash: Data) throws -> Data {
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
        guard values[Data(SignedMAC.attrsPrefix + [3])] == DER.oid(prefix + [1]),
              values[Data(SignedMAC.attrsPrefix + [4])] == DER.octets(hash)
        else { throw PDFObjectError.protectedDocument }
        return DER.field(49, attrs)
    }

    static func checkSignature(_ body: inout DER, data: Data, policy: Policy,
                               allowAttributes: Bool) throws -> [SignerInfo] {
        guard (1...16).contains(policy.pins.count) else { throw PDFObjectError.limit }
        var expected = [Data: SecCertificate]()
        for pin in policy.pins {
            let id = try DER.identifier(pin)
            guard expected[id] == nil else { throw PDFObjectError.invalid }
            expected[id] = pin
        }
        var certificates = [Data: SecCertificate]()
        if body.bytes.first == 160 {
            var certs = try body.sequence(160)
            guard certs.bytes.count <= 2 << 20 else { throw PDFObjectError.limit }
            while !certs.bytes.isEmpty {
                guard certificates.count < 32, let cert = try SecCertificateCreateWithData(nil, DER.seq(certs.take(48)) as CFData)
                else { throw PDFObjectError.invalid }
                let id = try DER.identifier(cert)
                guard certificates[id] == nil else { throw PDFObjectError.invalid }
                certificates[id] = cert
            }
        }
        var lists = [Data]()
        if body.bytes.first == 161 {
            var crls = try body.sequence(161)
            guard !crls.bytes.isEmpty else { throw PDFObjectError.limit }
            while !crls.bytes.isEmpty {
                try Task.checkCancellation()
                let list = try DER.seq(crls.take(48))
                try checkCRL(list)
                lists.append(list)
            }
        }
        var signers = try body.sequence(49)
        var results = [SignerInfo]()
        var contentHash: Data?
        while !signers.bytes.isEmpty {
            try Task.checkCancellation()
            var signer = try signers.sequence()
            try signer.expect(2, [1])
            let id = try DER.seq(signer.take(48))
            guard let pinned = expected.removeValue(forKey: id),
                  certificates[id].map({ CFEqual($0, pinned) }) ?? certificates.isEmpty,
                  let key = try ExtendedKey.publicKey(pinned), key.isSM2 else { throw PDFObjectError.protectedDocument }
            try algorithm(&signer, sm3)
            let message: Data
            if allowAttributes && signer.bytes.first == 160 {
                let hash = try contentHash ?? digest(data, gap: data.startIndex..<data.startIndex)
                contentHash = hash
                message = try signedMessage(signer.take(160), hash: hash)
            } else {
                message = data
            }
            try algorithm(&signer, sm2)
            let value = try signer.take(4)
            let attrs = try readUnsigned(&signer)
            guard signer.bytes.isEmpty, (1...80).contains(value.count) else { throw PDFObjectError.invalid }
            _ = try key.sm2(message, verifying: value)
            var path = [SecCertificate]()
            if let anchors = policy.anchors {
                path = try validate(pinned, intermediates: certificates.filter { $0.key != id }.map(\.value),
                                    anchors: anchors, crls: policy.crls.isEmpty ? lists : policy.crls, date: policy.date, online: policy.online)
            }
            results.append((pinned, path, attrs))
        }
        guard body.bytes.isEmpty, expected.isEmpty else { throw PDFObjectError.protectedDocument }
        return results
    }

    package static func sign(_ data: Data, using signing: Signing, detached: Bool) throws -> Data {
        guard data.count <= 512 << 20 else { throw PDFObjectError.limit }
        let payload = detached ? Data() : DER.field(160, DER.octets(data))
        let content = DER.seq(DER.oid(prefix + [1]) + payload)
        let tail = try signature(data, signing: signing, attributes: true)
        return try wrap(digests + content + tail, as: .signed)
    }

    package static func verify(_ data: Data, policy: Policy, detachedContent: Data?) throws -> Result {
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
        let signers = try checkSignature(&body, data: payload, policy: policy, allowAttributes: true)
        return (Data(payload), signers)
    }
}
