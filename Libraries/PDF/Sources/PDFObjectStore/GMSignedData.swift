import Foundation
import Security

extension GMEnvelope {
    enum Kind: UInt8 { case signed = 2, enveloped = 3, combined = 4 }

    private static let sm3 = DER.oid([42, 129, 28, 207, 85, 1, 131, 17])
    private static let sm2 = DER.oid([42, 129, 28, 207, 85, 1, 130, 45, 1])
    private static let null = Data([5, 0])
    static let digests = DER.field(49, DER.seq(sm3 + null))

    private static func algorithm(_ input: inout DER, _ oid: Data) throws {
        let value = try input.take(48)
        guard value == oid || value == oid + null else { throw PDFObjectError.unsupported }
    }

    static func checkDigests(_ body: inout GMStream) throws {
        var set = try DER(bytes: body.field(49).bytes(maximum: 1024))
        var count = 0
        repeat {
            try algorithm(&set, sm3)
            count += 1
            guard count <= 16 else { throw PDFObjectError.limit }
        } while !set.bytes.isEmpty
    }

    static func signature(_ data: GMStream?, signing: Signing, attributes: Bool,
                          digest: Data? = nil, direct: [ExtendedKey.Signer]? = nil) throws -> Data {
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
            for list in signing.crls {
                try Task.checkCancellation()
                try checkCRL(list)
            }
            tail.append(DER.field(161, sortedSet(signing.crls)))
        }
        let message: GMStream?
        let signed: Data
        if attributes {
            guard let hash = try digest ?? data?.digest() else { throw PDFObjectError.invalid }
            let attrs = SignedMAC.attribute(Data(SignedMAC.attrsPrefix + [3]), DER.oid(prefix + [1]))
                + SignedMAC.attribute(Data(SignedMAC.attrsPrefix + [4]), DER.octets(hash))
            signed = DER.field(160, attrs)
            message = GMStream(DER.field(49, attrs))
        } else {
            signed = Data()
            message = data
        }
        var ids = Set<Data>()
        var infos = [Data]()
        for (index, signer) in signing.signers.enumerated() {
            try Task.checkCancellation()
            let id = try DER.identifier(signer.key.certificate)
            guard ids.insert(id).inserted else { throw PDFObjectError.invalid }
            var info = SignedMAC.version + id + DER.seq(sm3 + null) + signed
            info.append(DER.seq(sm2 + null))
            if let direct {
                guard !attributes, direct.count == signing.signers.count else { throw PDFObjectError.invalid }
                info.append(try DER.octets(direct[index].finish()))
            } else {
                guard let message else { throw PDFObjectError.invalid }
                info.append(try DER.octets(signer.key.key.sm2(message)))
            }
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

    // Direct SM2 signatures include the signer identity in the digest.
    // Initialise one context per pinned key before receiving the message.
    final class Verification {
        let digest: GMStream.Digest
        var direct = [Data: ExtendedKey.Verifier]()

        init(_ policy: Policy) throws {
            guard (1...16).contains(policy.pins.count) else { throw PDFObjectError.limit }
            digest = try GMStream.Digest()
            for pin in policy.pins {
                let id = try DER.identifier(pin)
                guard direct[id] == nil, let key = try ExtendedKey.publicKey(pin), key.isSM2
                else { throw PDFObjectError.invalid }
                direct[id] = try ExtendedKey.Verifier(key)
            }
        }

        func update(_ bytes: Data) throws {
            try digest.update(bytes)
            for context in direct.values { try context.update(bytes) }
        }
    }

    static func checkSignature(_ body: inout GMStream, data: GMStream?, policy: Policy,
                               allowAttributes: Bool, verification: Verification? = nil) throws -> [SignerInfo] {
        guard (1...16).contains(policy.pins.count) else { throw PDFObjectError.limit }
        var expected = [Data: SecCertificate]()
        for pin in policy.pins {
            let id = try DER.identifier(pin)
            guard expected[id] == nil else { throw PDFObjectError.invalid }
            expected[id] = pin
        }
        var certificates = [Data: SecCertificate]()
        if try body.first() == 160 {
            var certs = try DER(bytes: body.field(160).bytes(maximum: 2 << 20))
            while !certs.bytes.isEmpty {
                guard certificates.count < 32, let cert = try SecCertificateCreateWithData(nil, DER.seq(certs.take(48)) as CFData)
                else { throw PDFObjectError.invalid }
                let id = try DER.identifier(cert)
                guard certificates[id] == nil else { throw PDFObjectError.invalid }
                certificates[id] = cert
            }
        }
        var lists = [Data]()
        if try body.first() == 161 {
            var crls = try body.field(161)
            guard crls.count > 0 else { throw PDFObjectError.limit }
            while crls.count > 0 {
                try Task.checkCancellation()
                let list = try DER.seq(crls.field(48).bytes(maximum: Int.max))
                try checkCRL(list)
                lists.append(list)
            }
        }
        var signers = try body.field(49)
        var results = [SignerInfo]()
        var contentHash: Data?
        while signers.count > 0 {
            try Task.checkCancellation()
            var signer = try DER(bytes: signers.field(48).bytes(maximum: 3 << 20))
            try signer.expect(2, [1])
            let id = try DER.seq(signer.take(48))
            guard let pinned = expected.removeValue(forKey: id),
                  certificates[id].map({ CFEqual($0, pinned) }) ?? certificates.isEmpty,
                  let key = try ExtendedKey.publicKey(pinned), key.isSM2 else { throw PDFObjectError.protectedDocument }
            try algorithm(&signer, sm3)
            let message: GMStream?
            let attributes = allowAttributes && signer.bytes.first == 160
            if attributes {
                guard let hash = try contentHash ?? verification?.digest.finish() ?? data?.digest()
                else { throw PDFObjectError.invalid }
                contentHash = hash
                message = try GMStream(signedMessage(signer.take(160), hash: hash))
            } else {
                message = data
            }
            try algorithm(&signer, sm2)
            let value = try signer.take(4)
            let attrs = try readUnsigned(&signer)
            guard signer.bytes.isEmpty, (1...80).contains(value.count) else { throw PDFObjectError.invalid }
            if let verification, !attributes {
                guard let context = verification.direct[id] else { throw PDFObjectError.invalid }
                try context.finish(value)
            } else {
                guard let message else { throw PDFObjectError.invalid }
                _ = try key.sm2(message, verifying: value)
            }
            var path = [SecCertificate]()
            if let anchors = policy.anchors {
                path = try validate(pinned, intermediates: certificates.filter { $0.key != id }.map(\.value),
                                    anchors: anchors, crls: policy.crls.isEmpty ? lists : policy.crls, date: policy.date, online: policy.online)
            }
            results.append((pinned, path, attrs))
        }
        guard body.count == 0, expected.isEmpty else { throw PDFObjectError.protectedDocument }
        return results
    }

    static func sign(_ data: GMStream, using signing: Signing, detached: Bool,
                     write: (Data) throws -> Void) throws {
        let tail = try signature(data, signing: signing, attributes: true)
        let length = detached ? 0 : data.count
        try write(signedHeader(length, detached: detached, tail: tail))
        if !detached { try data.chunks(write) }
        try write(tail)
    }

    static func signedHeader(_ length: Int, detached: Bool, tail: Data) throws -> Data {
        let payload = try detached ? Data() : header(160, DER.header(4, count: length), remaining: length)
        let content = try header(48, DER.oid(prefix + [1]) + payload, remaining: length)
        guard length <= Int.max - tail.count else { throw PDFObjectError.limit }
        return try wrap(digests + content, as: .signed, remaining: length + tail.count)
    }

    package static func sign(_ data: Data, using signing: Signing, detached: Bool) throws -> Data {
        var output = Data()
        try sign(GMStream(data), using: signing, detached: detached) { output.append($0) }
        return output
    }

    static func signedPayload(_ input: GMStream, detached: GMStream?) throws -> (GMStream, GMStream) {
        var body = try unwrap(input, as: .signed)
        try checkDigests(&body)
        var content = try body.field(48)
        try content.expect(6, prefix + [1])
        let payload: GMStream
        if let detached {
            payload = detached
        } else {
            var explicit = try content.field(160)
            payload = try explicit.field(4)
            guard explicit.count == 0 else { throw PDFObjectError.invalid }
        }
        guard content.count == 0 else { throw PDFObjectError.invalid }
        return (payload, body)
    }

    package static func verify(_ data: Data, policy: Policy, detachedContent: Data?) throws -> Result {
        let (payload, tail) = try signedPayload(GMStream(data), detached: detachedContent.map(GMStream.init))
        var body = tail
        let signers = try checkSignature(&body, data: payload, policy: policy, allowAttributes: true)
        return (try Data(payload.bytes(maximum: Int.max)), signers)
    }
}
