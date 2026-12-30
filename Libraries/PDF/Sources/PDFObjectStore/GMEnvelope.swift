import Foundation
internal import OpenSSL
import Security

/// GB/T 35275 containers with issuer-and-serial SM2 recipients.
package enum GMEnvelope {
    package enum Cipher { case sm4GCM, sm4CBC }
    private static let cbc: [UInt8] = [42, 129, 28, 207, 85, 1, 104, 2]
    static let prefix: [UInt8] = [42, 129, 28, 207, 85, 6, 1, 4, 2]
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

    // PDF object encoding is nonce || ciphertext || tag.
    static func crypt(_ data: Data, key: Data, decrypt: Bool) throws -> Data {
        var source = GMStream(data)
        let nonce = try decrypt ? source.take(12).bytes(maximum: 12) : PDFProtection.random(12)
        var output = decrypt ? Data() : nonce
        try transform(source, key: key, iv: nonce, cipher: .sm4GCM, decrypt: decrypt) { output.append($0) }
        return output
    }

    // Decryption sinks must be private until both finalization and any
    // requested signature and revocation checks have completed.
    private static func transform(_ input: GMStream, key: Data, iv: Data, cipher: Cipher, decrypt: Bool,
                                  write: (Data) throws -> Void) throws {
        let gcm = cipher == .sm4GCM
        guard key.count == 16, iv.count == (gcm ? 12 : 16),
              let algorithm = EVP_CIPHER_fetch(nil, gcm ? "SM4-GCM" : "SM4-CBC", nil)
        else { throw PDFObjectError.unsupported }
        defer { EVP_CIPHER_free(algorithm) }
        guard let ctx = EVP_CIPHER_CTX_new() else { throw PDFObjectError.limit }
        defer { EVP_CIPHER_CTX_free(ctx) }
        guard EVP_CipherInit_ex(ctx, algorithm, nil, Array(key), Array(iv), decrypt ? 0 : 1) == 1
        else { throw PDFObjectError.unsupported }
        var body = input, cursor = input
        var tag = [UInt8](repeating: 0, count: 16)
        if decrypt && gcm {
            body = try cursor.take(input.count - 16)
        } else if decrypt && (input.count == 0 || !input.count.isMultiple(of: 16)) {
            throw PDFObjectError.invalid
        }
        var buffer = Data(count: min(body.count, GMStream.block) + 16)
        try body.chunks { chunk in
            if chunk.isEmpty { return }
            var length: Int32 = 0
            let ok = buffer.withUnsafeMutableBytes { dst in
                chunk.withUnsafeBytes { src in
                    EVP_CipherUpdate(ctx, dst.bindMemory(to: UInt8.self).baseAddress, &length,
                                     src.bindMemory(to: UInt8.self).baseAddress, Int32(src.count))
                }
            }
            guard ok == 1, length >= 0, length <= buffer.count else { throw PDFObjectError.protectedDocument }
            try write(buffer.prefix(Int(length)))
        }
        if decrypt && gcm {
            tag = try Array(cursor.bytes(maximum: 16))
            guard EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_SET_TAG, 16, &tag) == 1
            else { throw PDFObjectError.protectedDocument }
        }
        var tail: Int32 = 0
        let ok = buffer.withUnsafeMutableBytes {
            EVP_CipherFinal_ex(ctx, $0.bindMemory(to: UInt8.self).baseAddress, &tail)
        }
        guard ok == 1, tail >= 0, tail <= buffer.count else { throw PDFObjectError.protectedDocument }
        if tail > 0 { try write(buffer.prefix(Int(tail))) }
        if gcm && !decrypt {
            guard EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_GET_TAG, 16, &tag) == 1 else { throw PDFObjectError.invalid }
            try write(Data(tag))
        }
    }

    package static func seal(_ data: Data, for certificates: [SecCertificate],
                             cipher: Cipher = .sm4GCM, signing: Signing? = nil) throws -> Data {
        var output = Data()
        try seal(GMStream(data), for: certificates, cipher: cipher, signing: signing) { output.append($0) }
        return output
    }

    static func seal(_ data: GMStream, for certificates: [SecCertificate], cipher: Cipher,
                     signing: Signing?, write: (Data) throws -> Void) throws {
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
        let iv = try PDFProtection.random(cipher == .sm4GCM ? 12 : 16)
        let algorithm = cipher == .sm4GCM
            ? DER.seq(DER.oid(gcm) + DER.seq(DER.octets(iv) + tagSize))
            : DER.seq(DER.oid(cbc) + DER.octets(iv))
        let tail = try signing.map { try signature(data, signing: $0, attributes: false) } ?? Data()
        let extra = cipher == .sm4GCM ? 16 : 16 - data.count % 16
        guard data.count <= Int.max - extra - tail.count else { throw PDFObjectError.limit }
        let size = data.count + extra
        let content = try header(48, DER.oid(prefix + [1]) + algorithm + DER.header(128, count: size), remaining: size)
        let fields = recipients + (signing == nil ? Data() : digests) + content
        try write(wrap(fields, as: signing == nil ? .enveloped : .combined, remaining: size + tail.count))
        try transform(data, key: secret, iv: iv, cipher: cipher, decrypt: false, write: write)
        try write(tail)
    }

    static func open(_ data: Data, with credential: PDFRecipient) throws -> Data? {
        try read(data, with: credential, cipher: .sm4GCM, policy: nil)?.data
    }

    package static func read(_ data: Data, with credential: PDFRecipient, cipher: Cipher,
                             policy: Policy?) throws -> Result? {
        var plain = Data()
        guard var body = try decrypt(GMStream(data), with: credential, cipher: cipher,
                                     signed: policy != nil, write: { plain.append($0) }) else { return nil }
        let infos = try policy.map { try checkSignature(&body, data: GMStream(plain), policy: $0, allowAttributes: false) }
        return (plain, infos ?? [])
    }

    static func decrypt(_ data: GMStream, with credential: PDFRecipient, cipher: Cipher, signed: Bool,
                        write: (Data) throws -> Void) throws -> GMStream? {
        var body = try unwrap(data, as: signed ? .combined : .enveloped)
        var entries = try DER(bytes: body.field(49).bytes(maximum: 2 << 20))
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
        guard !ids.isEmpty else { throw PDFObjectError.invalid }
        if signed { try checkDigests(&body) }
        var content = try body.field(48)
        try content.expect(6, prefix + [1])
        var algorithm = try DER(bytes: content.field(48).bytes(maximum: 128))
        let payload = try content.field(128)
        guard content.count == 0, signed || body.count == 0 else { throw PDFObjectError.invalid }
        let iv: Data
        switch cipher {
        case .sm4GCM:
            try algorithm.expect(6, gcm)
            var params = try algorithm.sequence()
            iv = try params.take(4)
            try params.expect(2, [16])
            guard params.bytes.isEmpty else { throw PDFObjectError.invalid }
        case .sm4CBC:
            try algorithm.expect(6, cbc)
            iv = try algorithm.take(4)
        }
        guard algorithm.bytes.isEmpty else { throw PDFObjectError.invalid }
        guard let secret else { return nil }
        try transform(payload, key: secret, iv: iv, cipher: cipher, decrypt: true, write: write)
        return body
    }
}
