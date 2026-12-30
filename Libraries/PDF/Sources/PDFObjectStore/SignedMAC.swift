import CryptoKit
import Foundation
import Security

/// Detached CMS with one signer. Signature integrity is separate from trust
/// evaluation, which requires the caller's trust anchors and validation time.
struct SignedMAC {
    static let macOID = Data([40, 129, 250, 4, 1, 2])
    static let attrsPrefix: [UInt8] = [42, 134, 72, 134, 247, 13, 1, 9]
    static let version = Data([2, 1, 1])
    static let rsa = DER.seq(DER.oid(DER.rsa + [1]) + Data([5, 0]))
    static let ec = DER.seq(DER.oid([42, 134, 72, 206, 61, 4, 3, 2]))
    static let sm2 = DER.seq(DER.oid([42, 129, 28, 207, 85, 1, 131, 117]))
    static let sm3 = DER.seq(DER.oid([42, 129, 28, 207, 85, 1, 131, 17]))
    static let slot = Data(repeating: 32, count: 48)
    static let capacity = 16384

    static func digest(_ data: Data, gap: Range<Int>) -> Data {
        var hash = SHA256()
        hash.update(data: data[..<gap.lowerBound])
        hash.update(data: data[gap.upperBound...])
        return Data(hash.finalize())
    }

    static func attribute(_ oid: Data, _ value: Data) -> Data {
        DER.seq(DER.field(6, oid) + DER.field(49, value))
    }

    static func sign(_ data: inout Data, range: Range<Int>, gap: Range<Int>,
                     identity: PDFProtection.Signer, mac: PDFMAC?) throws {
        let values = Data("0 \(gap.lowerBound) \(gap.upperBound) \(data.count - gap.upperBound)".utf8)
        guard values.count <= range.count else { throw PDFObjectError.limit }
        data.replaceSubrange(range.prefix(values.count), with: values)
        let cert: SecCertificate
        let hash: Data
        let algorithm: Data
        let create: (Data) throws -> Data
        switch identity {
        case .system(let identity):
            var certificate: SecCertificate?
            var key: SecKey?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess,
                  SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess,
                  let certificate, let key else { throw PDFObjectError.protectedDocument }
            cert = certificate
            hash = DER.sha256
            let rsaKey = SecKeyIsAlgorithmSupported(key, .sign, .rsaSignatureMessagePKCS1v15SHA256)
            algorithm = rsaKey ? rsa : ec
            let mode: SecKeyAlgorithm = rsaKey ? .rsaSignatureMessagePKCS1v15SHA256 : .ecdsaSignatureMessageX962SHA256
            create = { message in
                guard !rsaKey || SecKeyGetBlockSize(key) >= 256,
                      let value = SecKeyCreateSignature(key, mode, message as CFData, nil) as Data?
                else { throw PDFObjectError.protectedDocument }
                return value
            }
        case .sm2(let identity):
            cert = identity.certificate
            hash = sm3
            algorithm = sm2
            create = { try identity.key.sm2($0) }
        }
        let id = try DER.identifier(cert)
        let documentDigest = try hash == sm3 ? GMEnvelope.digest(data, gap: gap) : digest(data, gap: gap)
        let attrs = attribute(Data(attrsPrefix + [3]), DER.oid(DER.pkcs7 + [1]))
            + attribute(Data(attrsPrefix + [4]), DER.octets(documentDigest))
        let signature = try create(DER.field(49, attrs))
        var signer = version + id + hash + DER.field(160, attrs) + algorithm + DER.octets(signature)
        if let mac {
            let token = try mac.token(digest(data, gap: gap), key: SymmetricKey(size: .bits256), signature: signature)
            signer.append(DER.field(161, attribute(macOID, token)))
        }
        let info = DER.seq(signer)
        let header = version + DER.field(49, hash) + DER.seq(DER.oid(DER.pkcs7 + [1]))
        let body = DER.seq(header + DER.field(160, SecCertificateCopyData(cert) as Data) + DER.field(49, info))
        let cms = DER.seq(DER.oid(DER.pkcs7 + [2]) + DER.field(160, body))
        guard cms.count <= capacity else { throw PDFObjectError.limit }
        var encoded = Data()
        encoded.appendHexString(cms + Data(count: capacity - cms.count))
        guard gap.count == encoded.count else { throw PDFObjectError.invalid }
        data.replaceSubrange(gap, with: encoded)
    }

    static func extract(_ bytes: Data, data: Data, gap: Range<Int>, pinned: SecCertificate? = nil) throws -> (Data, Data) {
        var der = DER(bytes: bytes)
        var info = try der.sequence()
        try info.expect(6, DER.pkcs7 + [2])
        var wrapper = try info.sequence(160)
        var body = try wrapper.sequence()
        guard der.bytes.allSatisfy({ $0 == 0 }), info.bytes.isEmpty, wrapper.bytes.isEmpty else {
            throw PDFObjectError.invalid
        }
        _ = try body.take(2)
        let algorithms = try body.take(49)
        var content = try body.sequence()
        try content.expect(6, DER.pkcs7 + [1])
        guard content.bytes.isEmpty else { throw PDFObjectError.invalid }
        var certs = try body.sequence(160)
        if body.bytes.first == 161 { _ = try body.take(161) }
        var signers = try body.sequence(49)
        var signer = try signers.sequence()
        try signer.expect(2, [1])
        let id = try DER.seq(signer.take(48))
        let hash = try DER.seq(signer.take(48))
        let attrs = try signer.take(160)
        let algorithm = try DER.seq(signer.take(48))
        let signature = try signer.take(4)
        let unsigned = try signer.bytes.isEmpty ? Data() : signer.take(161)
        guard body.bytes.isEmpty, signers.bytes.isEmpty, signer.bytes.isEmpty,
              (hash == sm3 && algorithms == sm3) || hash == DER.sha256 || hash == DER.seq(DER.oid([96, 134, 72, 1, 101, 3, 4, 2, 1]))
        else { throw PDFObjectError.unsupported }
        var matched: SecCertificate?
        var count = 0
        while !certs.bytes.isEmpty {
            count += 1
            guard count <= 32, let cert = try SecCertificateCreateWithData(nil, DER.seq(certs.take(48)) as CFData)
            else { throw PDFObjectError.invalid }
            if try DER.identifier(cert) == id {
                guard matched == nil else { throw PDFObjectError.invalid }
                matched = cert
            }
        }
        guard let matched else { throw PDFObjectError.protectedDocument }
        let digest: Data
        if algorithm == sm2 {
            guard hash == sm3, let key = try ExtendedKey.publicKey(matched),
                  pinned.map({ CFEqual($0, matched) }) ?? true else { throw PDFObjectError.protectedDocument }
            _ = try key.sm2(DER.field(49, attrs), verifying: signature)
            digest = try GMEnvelope.digest(data, gap: gap)
        } else {
            guard hash != sm3, pinned == nil else { throw PDFObjectError.unsupported }
            let mode: SecKeyAlgorithm
            if algorithm == rsa || algorithm == DER.seq(DER.oid(DER.rsa + [11]) + Data([5, 0])) {
                mode = .rsaSignatureMessagePKCS1v15SHA256
            } else if algorithm == ec {
                mode = .ecdsaSignatureMessageX962SHA256
            } else { throw PDFObjectError.unsupported }
            guard let key = SecCertificateCopyKey(matched),
                  SecKeyVerifySignature(key, mode, DER.field(49, attrs) as CFData, signature as CFData, nil)
            else { throw PDFObjectError.protectedDocument }
            digest = Self.digest(data, gap: gap)
        }

        func attributes(_ bytes: Data) throws -> [Data: Data] {
            var fields = DER(bytes: bytes)
            var result = [Data: Data]()
            while !fields.bytes.isEmpty {
                var entry = try fields.sequence()
                let name = try entry.take(6)
                guard result.count < 128, result[name] == nil else { throw PDFObjectError.invalid }
                result[name] = try entry.take(49)
                guard entry.bytes.isEmpty else { throw PDFObjectError.invalid }
            }
            return result
        }
        let signed = try attributes(attrs)
        guard signed[Data(attrsPrefix + [3])] == DER.oid(DER.pkcs7 + [1]),
              signed[Data(attrsPrefix + [4])] == DER.octets(digest) else { throw PDFObjectError.protectedDocument }
        if pinned != nil && unsigned.isEmpty { return (Data(), signature) }
        guard let token = try attributes(unsigned)[macOID] else { throw PDFObjectError.protectedDocument }
        return (token, signature)
    }
}

extension PDFSM2Key {
    /// Verify the single detached signature against an explicitly trusted
    /// certificate. The caller separately authenticates any encrypted document.
    package static func verify(_ data: Data, certificate: SecCertificate) throws {
        let data = Data(data)
        let store = try PDFObjectStore(data, permissionsOnly: true)
        guard let root = store.catalogReference, let form = try store.object(root).dictionary?["AcroForm"],
              let fields = try store.dictionary(form)["Fields"]?.array, fields.count == 1,
              let widget = fields.first?.reference, let field = try store.object(widget).dictionary,
              field["FT"]?.name == "Sig", let ref = field["V"]?.reference, !store.isPacked(ref),
              let sig = try store.object(ref).dictionary, sig["Type"]?.name == "Sig",
              sig["SubFilter"]?.name == "adbe.pkcs7.detached", let value = sig["Contents"],
              value.range.upperBound <= data.count, data[value.range.lowerBound] == 60,
              sig["ByteRange"]?.array?.map(\.integer) == [0, value.range.lowerBound, value.range.upperBound,
                                                       data.count - value.range.upperBound]
        else { throw PDFObjectError.invalid }
        let bytes = try value.stringBytes(limit: 2 << 20)
        guard value.range.count == 2 * bytes.count + 2 else { throw PDFObjectError.invalid }
        _ = try SignedMAC.extract(bytes, data: data, gap: value.range, pinned: certificate)
    }
}
