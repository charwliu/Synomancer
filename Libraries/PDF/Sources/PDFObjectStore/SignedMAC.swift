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
                     identity: SecIdentity, mac: PDFMAC) throws {
        let values = Data("0 \(gap.lowerBound) \(gap.upperBound) \(data.count - gap.upperBound)".utf8)
        guard values.count <= range.count else { throw PDFObjectError.limit }
        data.replaceSubrange(range.prefix(values.count), with: values)
        var cert: SecCertificate?
        var key: SecKey?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess,
              SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess,
              let cert, let key else { throw PDFObjectError.protectedDocument }
        let id = try DER.identifier(cert)
        let digest = digest(data, gap: gap)
        let attrs = attribute(Data(attrsPrefix + [3]), DER.oid(DER.pkcs7 + [1]))
            + attribute(Data(attrsPrefix + [4]), DER.octets(digest))
        let rsaKey = SecKeyIsAlgorithmSupported(key, .sign, .rsaSignatureMessagePKCS1v15SHA256)
        let algorithm: SecKeyAlgorithm = rsaKey ? .rsaSignatureMessagePKCS1v15SHA256 : .ecdsaSignatureMessageX962SHA256
        guard !rsaKey || SecKeyGetBlockSize(key) >= 256,
              let signature = SecKeyCreateSignature(key, algorithm, DER.field(49, attrs) as CFData, nil) as Data?
        else { throw PDFObjectError.protectedDocument }
        let token = try mac.token(digest, key: SymmetricKey(size: .bits256), signature: signature)
        let signer = version + id + DER.sha256 + DER.field(160, attrs) + (rsaKey ? rsa : ec)
        let info = DER.seq(signer + DER.octets(signature) + DER.field(161, attribute(macOID, token)))
        let header = version + DER.field(49, DER.sha256) + DER.seq(DER.oid(DER.pkcs7 + [1]))
        let body = DER.seq(header + DER.field(160, SecCertificateCopyData(cert) as Data) + DER.field(49, info))
        let cms = DER.seq(DER.oid(DER.pkcs7 + [2]) + DER.field(160, body))
        guard cms.count <= capacity else { throw PDFObjectError.limit }
        var encoded = Data()
        encoded.appendHexString(cms + Data(count: capacity - cms.count))
        guard gap.count == encoded.count else { throw PDFObjectError.invalid }
        data.replaceSubrange(gap, with: encoded)
    }

    static func extract(_ bytes: Data, digest: Data) throws -> (Data, Data) {
        var der = DER(bytes: bytes)
        var info = try der.sequence()
        try info.expect(6, DER.pkcs7 + [2])
        var wrapper = try info.sequence(160)
        var body = try wrapper.sequence()
        guard der.bytes.allSatisfy({ $0 == 0 }), info.bytes.isEmpty, wrapper.bytes.isEmpty else {
            throw PDFObjectError.invalid
        }
        _ = try body.take(2)
        _ = try body.take(49)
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
        let unsigned = try signer.take(161)
        guard body.bytes.isEmpty, signers.bytes.isEmpty, signer.bytes.isEmpty,
              hash == DER.sha256 || hash == DER.seq(DER.oid([96, 134, 72, 1, 101, 3, 4, 2, 1]))
        else { throw PDFObjectError.unsupported }
        var key: SecKey?
        var count = 0
        while !certs.bytes.isEmpty {
            count += 1
            guard count <= 32, let cert = try SecCertificateCreateWithData(nil, DER.seq(certs.take(48)) as CFData)
            else { throw PDFObjectError.invalid }
            if try DER.identifier(cert) == id {
                guard key == nil else { throw PDFObjectError.invalid }
                key = SecCertificateCopyKey(cert)
            }
        }
        let mode: SecKeyAlgorithm
        if algorithm == rsa || algorithm == DER.seq(DER.oid(DER.rsa + [11]) + Data([5, 0])) {
            mode = .rsaSignatureMessagePKCS1v15SHA256
        } else if algorithm == ec {
            mode = .ecdsaSignatureMessageX962SHA256
        } else { throw PDFObjectError.unsupported }
        guard let key, SecKeyVerifySignature(key, mode, DER.field(49, attrs) as CFData, signature as CFData, nil)
        else { throw PDFObjectError.protectedDocument }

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
              signed[Data(attrsPrefix + [4])] == DER.octets(digest),
              let token = try attributes(unsigned)[macOID] else { throw PDFObjectError.protectedDocument }
        return (token, signature)
    }
}
