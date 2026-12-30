import CommonCrypto
import CryptoKit
import Foundation

/// Input-only adapter for ISO 32000-1 §7.6.3. Verify the supplied credential
/// before exposing content. Never emit RC4 or reuse an old object key for writes.
struct LegacySecurity {
    private let key: Data
    let output: PDFProtection?

    private static let padding = Data([
        0x28, 0xbf, 0x4e, 0x5e, 0x4e, 0x75, 0x8a, 0x41, 0x64, 0x00, 0x4e, 0x56, 0xff, 0xfa, 0x01, 0x08,
        0x2e, 0x2e, 0x00, 0xb6, 0xd0, 0x68, 0x3e, 0x80, 0x2f, 0x0c, 0xa9, 0xfe, 0x64, 0x53, 0x69, 0x7a
    ])

    private static func digest(_ data: Data) -> Data { Data(Insecure.MD5.hash(data: data)) }

    private static func rc4(_ input: Data, key: Data) throws -> Data {
        if input.isEmpty { return Data() }
        var output = Data(count: input.count)
        var count = 0
        let status = output.withUnsafeMutableBytes { destination in
            input.withUnsafeBytes { source in
                key.withUnsafeBytes { secret in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmRC4), 0,
                            secret.baseAddress, secret.count, nil, source.baseAddress, source.count,
                            destination.baseAddress, destination.count, &count)
                }
            }
        }
        guard status == kCCSuccess, count == input.count else { throw PDFObjectError.protectedDocument }
        return output
    }

    init(_ fields: PDFDictionary, password: PDFCredential, id: Data, revision: Int, flags: Int32, metadata: Bool) throws {
        guard !id.isEmpty, let version = fields["V"]?.integer,
              [(2, 1), (3, 2), (4, 4)].contains(where: { $0 == (revision, version) }),
              let o = try fields["O"]?.stringBytes(), o.count == 32,
              let u = try fields["U"]?.stringBytes(), u.count == 32,
              password.bytes.count <= 32
        else { throw PDFObjectError.unsupported }
        let bits = fields["Length"]?.integer ?? 40
        guard (40...128).contains(bits), bits.isMultiple(of: 8), revision != 2 || bits == 40 else {
            throw PDFObjectError.unsupported
        }
        let length = bits / 8
        // Algorithms 3, 7 and 2. Only the owner path can create an editing session.
        var wrap = Self.digest((password.bytes + Self.padding).prefix(32))
        if revision >= 3 {
            for _ in 0..<50 { wrap = Self.digest(wrap) }
        }
        var padded = o
        for round in (0..<(revision == 2 ? 1 : 20)).reversed() {
            padded = try Self.rc4(padded, key: Data(wrap.prefix(length).map { $0 ^ UInt8(round) }))
        }
        func verifiedKey(_ padded: Data) throws -> Data? {
            var word = flags.littleEndian
            var material = padded + o + withUnsafeBytes(of: &word) { Data($0) } + id
            if !metadata { material.append(contentsOf: [255, 255, 255, 255]) }
            var hash = Self.digest(material)
            if revision >= 3 {
                for _ in 0..<50 { hash = Self.digest(hash.prefix(length)) }
            }
            let key = hash.prefix(length)
            var check = revision == 2 ? Self.padding : Self.digest(Self.padding + id)
            for round in 0..<(revision == 2 ? 1 : 20) {
                check = try Self.rc4(check, key: Data(key.map { $0 ^ UInt8(round) }))
            }
            return zip(check, u).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 ? key : nil
        }
        if !password.bytes.isEmpty, let verified = try verifiedKey(padded) {
            key = verified
        } else {
            // Only EFOpen needs independent user authentication. A valid U
            // record may read its payload but never issues writer credentials.
            guard revision == 4, try PDFCryptFilters.attachmentFilter(fields) != nil,
                  let verified = try verifiedKey((password.bytes + Self.padding).prefix(32)) else {
                throw PDFObjectError.protectedDocument
            }
            key = verified
            output = nil
            return
        }

        guard let size = (0...32).first(where: { padded.dropFirst($0) == Self.padding.prefix(32 - $0) })
        else { throw PDFObjectError.unsupported }
        var rights = flags
        if revision == 2 {
            // R2 reserved bits aren't independent grants in a modern handler.
            rights = -3904 | (flags & 60)
            if flags & 4 != 0 { rights |= 2048 }
            if flags & 8 != 0 { rights |= 1024 }
            if flags & 16 != 0 { rights |= 512 }
            if flags & 32 != 0 { rights |= 256 }
        }
        output = try PDFProtection(user: password.migratedUser(padded.prefix(size)), owner: password.text, permissions: rights)
    }

    static func objectKey(_ key: Data, at ref: PDFObjectReference, aes: Bool) throws -> Data {
        guard (1...0xffffff).contains(ref.number), (0...65535).contains(ref.generation) else {
            throw PDFObjectError.invalid
        }
        var material = key
        for n in [ref.number, ref.number >> 8, ref.number >> 16, ref.generation, ref.generation >> 8] {
            material.append(UInt8(truncatingIfNeeded: n))
        }
        if aes { material.append(contentsOf: "sAlT".utf8) }
        return Self.digest(material).prefix(min(key.count + 5, 16))
    }

    func open(_ bytes: Data, at ref: PDFObjectReference, aes: Bool) throws -> Data {
        let objectKey = try Self.objectKey(key, at: ref, aes: aes)
        if aes { return try PDFProtection.openAES(bytes, key: objectKey) }
        return try Self.rc4(bytes, key: objectKey)
    }
}
