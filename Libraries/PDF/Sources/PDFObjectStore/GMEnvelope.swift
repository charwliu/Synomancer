import Foundation
internal import OpenSSL
import Security

/// GB/T 35275 EnvelopedData, issuer-and-serial SM2 recipients and SM4-GCM.
package enum GMEnvelope {
    private static let prefix: [UInt8] = [42, 129, 28, 207, 85, 6, 1, 4, 2]
    private static let gcm: [UInt8] = [42, 129, 28, 207, 85, 1, 104, 8]
    private static let tagSize = Data([2, 1, 16])

    static func digest(_ data: Data, gap: Range<Int>) throws -> Data {
        guard let ctx = EVP_MD_CTX_new() else { throw PDFObjectError.limit }
        defer { EVP_MD_CTX_free(ctx) }
        var out = [UInt8](repeating: 0, count: 32)
        var length: UInt32 = 0
        guard EVP_DigestInit_ex(ctx, EVP_sm3(), nil) == 1,
              data[..<gap.lowerBound].withUnsafeBytes({ EVP_DigestUpdate(ctx, $0.baseAddress, $0.count) }) == 1,
              data[gap.upperBound...].withUnsafeBytes({ EVP_DigestUpdate(ctx, $0.baseAddress, $0.count) }) == 1,
              EVP_DigestFinal_ex(ctx, &out, &length) == 1, length == 32 else { throw PDFObjectError.unsupported }
        return Data(out)
    }

    // Object encoding is nonce || ciphertext || tag. Never release plaintext
    // until EVP_CipherFinal_ex has authenticated the full input.
    static func crypt(_ data: Data, key: Data, decrypt: Bool) throws -> Data {
        let overhead = decrypt ? 28 : 0
        guard (0...(512 << 20)).contains(data.count - overhead) else { throw PDFObjectError.limit }
        guard key.count == 16,
              let cipher = EVP_CIPHER_fetch(nil, "SM4-GCM", nil) else { throw PDFObjectError.unsupported }
        defer { EVP_CIPHER_free(cipher) }
        guard let ctx = EVP_CIPHER_CTX_new() else { throw PDFObjectError.limit }
        defer { EVP_CIPHER_CTX_free(ctx) }
        let nonce = try decrypt ? Data(data.prefix(12)) : PDFProtection.random(12)
        let input = decrypt ? data.dropFirst(12).dropLast(16) : data
        var tag = decrypt ? Array(data.suffix(16)) : [UInt8](repeating: 0, count: 16)
        var out = Data(count: input.count + 16)
        let secret = Array(key), iv = Array(nonce)
        guard EVP_CipherInit_ex(ctx, cipher, nil, secret, iv, decrypt ? 0 : 1) == 1,
              !decrypt || EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_SET_TAG, 16, &tag) == 1
        else { throw PDFObjectError.protectedDocument }
        try out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self).baseAddress!
            var written: Int32 = 0, tail: Int32 = 0
            let status = input.withUnsafeBytes {
                EVP_CipherUpdate(ctx, dst, &written, $0.bindMemory(to: UInt8.self).baseAddress, Int32($0.count))
            }
            guard status == 1, written == input.count,
                  EVP_CipherFinal_ex(ctx, dst.advanced(by: Int(written)), &tail) == 1, tail == 0
            else { throw PDFObjectError.protectedDocument }
        }
        out.count = input.count
        if decrypt { return out }
        guard EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_GET_TAG, 16, &tag) == 1 else { throw PDFObjectError.invalid }
        return nonce + out + Data(tag)
    }

    package static func seal(_ data: Data, for certificates: [SecCertificate]) throws -> Data {
        guard (1...128).contains(certificates.count) else { throw PDFObjectError.limit }
        let secret = try PDFProtection.random(16)
        var ids = Set<Data>()
        var entries = [Data]()
        var budget = 2 << 20
        for cert in certificates {
            let id = try DER.identifier(cert)
            guard ids.insert(id).inserted, let key = try ExtendedKey.publicKey(cert) else { throw PDFObjectError.invalid }
            let entry = try key.gmRecipient(secret, id: id)
            budget -= entry.count
            guard budget >= 0 else { throw PDFObjectError.limit }
            entries.append(entry)
        }
        let sorted = entries.sorted { $0.lexicographicallyPrecedes($1) }
        let recipients = DER.field(49, sorted.reduce(into: Data()) { $0.append($1) })
        let sealed = try crypt(data, key: secret, decrypt: false)
        let params = DER.seq(DER.octets(sealed.prefix(12)) + tagSize)
        let algorithm = DER.seq(DER.oid(gcm) + params)
        let content = DER.seq(DER.oid(prefix + [1]) + algorithm + DER.field(128, sealed.dropFirst(12)))
        let body = DER.seq(SignedMAC.version + recipients + content)
        return DER.seq(DER.oid(prefix + [3]) + DER.field(160, body))
    }

    package static func open(_ data: Data, with credential: PDFRecipient) throws -> Data? {
        guard data.count <= (515 << 20) else { throw PDFObjectError.limit }
        var der = DER(bytes: data)
        var info = try der.sequence()
        try info.expect(6, prefix + [3])
        var explicit = try info.sequence(160)
        var body = try explicit.sequence()
        try body.expect(2, [1])
        var entries = try body.sequence(49)
        guard entries.bytes.count <= 2 << 20 else { throw PDFObjectError.limit }
        var ids = Set<Data>()
        var secret: Data?
        while !entries.bytes.isEmpty {
            var entry = try entries.sequence()
            try entry.expect(2, [1])
            let id = try DER.seq(entry.take(48))
            let algorithm = try entry.take(48)
            let wrapped = try entry.take(4)
            guard ids.count < 128, ids.insert(id).inserted, entry.bytes.isEmpty,
                  ExtendedKey.isSM2Transport(algorithm) else { throw PDFObjectError.invalid }
            if id == credential.id, let key = credential.extended {
                secret = try key.decrypt(wrapped, algorithm: algorithm)
            }
        }
        var content = try body.sequence()
        try content.expect(6, prefix + [1])
        var algorithm = try content.sequence()
        try algorithm.expect(6, gcm)
        var params = try algorithm.sequence()
        let nonce = try params.take(4)
        try params.expect(2, [16])
        let payload = try content.take(128)
        guard !ids.isEmpty, nonce.count == 12, payload.count >= 16,
              [der, info, explicit, body, content, algorithm, params].allSatisfy({ $0.bytes.isEmpty })
        else { throw PDFObjectError.invalid }
        guard let secret else { return nil }
        return try crypt(nonce + payload, key: secret, decrypt: true)
    }
}
