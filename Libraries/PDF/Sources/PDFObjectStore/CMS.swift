import CryptoKit
import Foundation
import Security

/// Definite-length DER for the CMS profiles supported by the PDF handlers.
extension DER {
    static func field(_ tag: UInt8, _ value: Data) -> Data {
        header(tag, count: value.count) + value
    }

    static func header(_ tag: UInt8, count: Int) -> Data {
        var header = Data([tag])
        if count < 128 {
            header.append(UInt8(count))
        } else {
            var length = count.bigEndian
            let octets = withUnsafeBytes(of: &length) { Data($0).drop(while: { $0 == 0 }) }
            header.append(128 + UInt8(octets.count))
            header.append(octets)
        }
        return header
    }

    static func seq(_ content: Data) -> Data { field(48, content) }
    static func octets(_ content: Data) -> Data { field(4, content) }
    static func oid(_ bytes: [UInt8]) -> Data { field(6, Data(bytes)) }
    static let zero = Data([2, 1, 0])
    static let sha256 = seq(oid([96, 134, 72, 1, 101, 3, 4, 2, 1]) + Data([5, 0]))
    static let aes: [UInt8] = [96, 134, 72, 1, 101, 3, 4, 1]
    static let rsa: [UInt8] = [42, 134, 72, 134, 247, 13, 1, 1]
    static let pkcs7: [UInt8] = [42, 134, 72, 134, 247, 13, 1, 7]

    static func identifier(_ certificate: SecCertificate) throws -> Data {
        var der = DER(bytes: SecCertificateCopyData(certificate) as Data)
        var cert = try der.sequence()
        var tbs = try cert.sequence()
        if tbs.bytes.first == 0xa0 { _ = try tbs.take(0xa0) }
        let serial = try tbs.take(2)
        _ = try tbs.take(48)
        return try seq(seq(tbs.take(48)) + field(2, serial))
    }

    private static func recipientInfo(_ certificate: SecCertificate, secret: Data) throws -> Data {
        let id = try identifier(certificate)
        if let extended = try ExtendedKey.publicKey(certificate) {
            return try extended.recipientInfo(secret, id: id)
        }
        guard let key = SecCertificateCopyKey(certificate) else { throw PDFObjectError.invalid }
        let info: Data
        if SecKeyIsAlgorithmSupported(key, .encrypt, .rsaEncryptionOAEPSHA256) {
            guard SecKeyGetBlockSize(key) >= 256,
                  let wrapped = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA256, secret as CFData, nil)
            else { throw PDFObjectError.unsupported }
            let mgf = seq(oid(rsa + [8]) + sha256)
            let params = seq(field(160, sha256) + field(161, mgf))
            info = seq(zero + id + seq(oid(rsa + [7]) + params) + octets(wrapped as Data))
        } else {
            info = try Agreement.wrap(secret, for: key, id: id)
        }
        return info
    }

    // Non-default filters have one CMS envelope containing every recipient.
    // Appending reuses its content key and existing RecipientInfos.
    static func envelope(_ grant: Data, for certificates: [SecCertificate],
                         retaining prior: (Data, Data)? = nil) throws -> Data {
        let secret = try prior?.1 ?? PDFProtection.random(32)
        var infos = [Data]()
        if let prior {
            var der = DER(bytes: prior.0)
            var outer = try der.sequence()
            _ = try outer.take(6)
            var wrapper = try outer.sequence(160)
            var body = try wrapper.sequence()
            _ = try body.take(2)
            var entries = try body.sequence(49)
            while let tag = entries.bytes.first {
                guard infos.count < 256 else { throw PDFObjectError.limit }
                infos.append(try field(tag, entries.take(tag)))
            }
        }
        guard infos.count + certificates.count <= 256 else { throw PDFObjectError.limit }
        for certificate in certificates {
            infos.append(try recipientInfo(certificate, secret: secret))
        }
        let info = infos.sorted { $0.lexicographicallyPrecedes($1) }.reduce(Data(), +)
        let iv = try PDFProtection.random(16)
        let bytes = try PDFProtection.cipher(grant, key: secret, iv: iv, padding: true)
        let cipher: [Int: UInt8] = [16: 2, 24: 22, 32: 42]
        guard let mode = cipher[secret.count] else { throw PDFObjectError.invalid }
        let content = seq(oid(pkcs7 + [1]) + seq(oid(aes + [mode]) + octets(iv)) + field(128, bytes))
        let version = infos.contains { $0.first == 161 } ? Data([2, 1, 2]) : zero
        return seq(oid(pkcs7 + [3]) + field(160, seq(version + field(49, info) + content)))
    }
}

/// RFC 5753 ephemeral-static ECDH. Security performs the exchange and
/// X9.63 KDF, CryptoKit handles authenticated AES key wrapping.
enum Agreement {
    static let ec = DER.oid([42, 134, 72, 206, 61, 2, 1])
    static let scheme: [UInt8] = [43, 129, 4, 1, 11]
    static let curves = [256: DER.oid([42, 134, 72, 206, 61, 3, 1, 7]),
                         384: DER.oid([43, 129, 4, 0, 34]), 521: DER.oid([43, 129, 4, 0, 35])]

    static func size(_ key: SecKey) throws -> Int {
        guard let attrs = SecKeyCopyAttributes(key) as? [String: Any],
              attrs[kSecAttrKeyType as String] as? String == kSecAttrKeyTypeECSECPrimeRandom as String,
              let bits = attrs[kSecAttrKeySizeInBits as String] as? Int, curves[bits] != nil
        else { throw PDFObjectError.unsupported }
        return bits
    }

    static func parameters(algorithm: Data, ukm: Data) throws -> (UInt8, Int, Data) {
        var der = DER(bytes: algorithm)
        let oid = try der.take(6), wrap = try der.take(48)
        guard der.bytes.isEmpty, oid.dropLast().elementsEqual(scheme), let code = oid.last,
              (1...3).contains(code), let length = [16, 24, 32].first(where: {
                  DER.oid(DER.aes + [UInt8(($0 - 16) / 8 * 20 + 5)]) == wrap
              }) else { throw PDFObjectError.unsupported }
        var bits = UInt32(length * 8).bigEndian
        let count = withUnsafeBytes(of: &bits) { Data($0) }
        let shared = DER.seq(DER.seq(wrap) + ukm + DER.field(162, DER.octets(count)))
        return (code, length, shared)
    }

    static func exchange(_ key: SecKey, _ peer: SecKey, algorithm: Data, ukm: Data) throws -> SymmetricKey {
        let (code, length, shared) = try parameters(algorithm: algorithm, ukm: ukm)
        let modes: [UInt8: SecKeyAlgorithm] = [1: .ecdhKeyExchangeStandardX963SHA256,
                                               2: .ecdhKeyExchangeStandardX963SHA384,
                                               3: .ecdhKeyExchangeStandardX963SHA512]
        guard let mode = modes[code] else { throw PDFObjectError.unsupported }
        let options: [CFString: Any] = [SecKeyKeyExchangeParameter.requestedSize.rawValue: length,
                                        SecKeyKeyExchangeParameter.sharedInfo.rawValue: shared]
        guard let kek = SecKeyCopyKeyExchangeResult(key, mode, peer, options as CFDictionary, nil) as Data?,
              kek.count == length else { throw PDFObjectError.protectedDocument }
        return SymmetricKey(data: kek)
    }

    static func wrap(_ bytes: Data, for peer: SecKey, id: Data) throws -> Data {
        let bits = try size(peer)
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: bits]
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, nil), let pub = SecKeyCopyPublicKey(key),
              let point = SecKeyCopyExternalRepresentation(pub, nil) else { throw PDFObjectError.unsupported }
        let origin = DER.seq(ec + curves[bits]!) + DER.field(3, Data([0]) + (point as Data))
        let ukm = try DER.octets(PDFProtection.random(16))
        let algorithm = DER.oid(scheme + [bits == 256 ? 1 : bits == 384 ? 2 : 3]) + DER.seq(DER.oid(DER.aes + [45]))
        let kek = try exchange(key, peer, algorithm: algorithm, ukm: DER.field(160, ukm))
        return try recipientInfo(bytes, id: id, origin: origin, algorithm: algorithm, ukm: ukm, kek: kek)
    }

    static func recipientInfo(_ bytes: Data, id: Data, origin: Data, algorithm: Data, ukm: Data,
                              kek: SymmetricKey) throws -> Data {
        let wrapped = try AES.KeyWrap.wrap(SymmetricKey(data: bytes), using: kek)
        let prefix = Data([2, 1, 3]) + DER.field(160, DER.field(161, origin))
        return DER.field(161, prefix + DER.field(161, ukm) + DER.seq(algorithm) + DER.seq(DER.seq(id + DER.octets(wrapped))))
    }

    static func open(_ entry: inout DER, id: Data, key: SecKey?, extended: ExtendedKey?) throws -> Data? {
        try entry.expect(2, [3])
        var origin = try entry.sequence(160)
        var pub = try origin.sequence(161)
        let curve = try pub.take(48), point = try pub.take(3)
        var ukm = Data()
        if entry.bytes.first == 161 {
            var value = try entry.sequence(161)
            ukm = try DER.field(160, DER.octets(value.take(4)))
            guard value.bytes.isEmpty else { throw PDFObjectError.invalid }
        }
        let algorithm = try entry.take(48)
        var recipients = try entry.sequence()
        var wrapped: Data?
        var count = 0
        while !recipients.bytes.isEmpty {
            count += 1
            guard count <= 256 else { throw PDFObjectError.limit }
            var recipient = try recipients.sequence()
            guard try DER.seq(recipient.take(48)) == id else { continue }
            guard wrapped == nil else { throw PDFObjectError.invalid }
            wrapped = try recipient.take(4)
            guard recipient.bytes.isEmpty else { throw PDFObjectError.invalid }
        }
        guard let wrapped else { return nil }
        guard origin.bytes.isEmpty, pub.bytes.isEmpty, entry.bytes.isEmpty, [24, 32, 40].contains(wrapped.count)
        else { throw PDFObjectError.invalid }
        if let extended {
            return try extended.unwrap(wrapped, curve: curve, point: point, algorithm: algorithm, ukm: ukm)
        }
        guard let key else { throw PDFObjectError.invalid }
        let bits = try size(key)
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        guard curve == ec || curve == ec + curves[bits]!, point.first == 0, point.dropFirst().first == 4,
              point.count == 2 + 2 * ((bits + 7) / 8),
              let peer = SecKeyCreateWithData(Data(point.dropFirst()) as CFData, attrs as CFDictionary, nil)
        else { throw PDFObjectError.invalid }
        let kek = try exchange(key, peer, algorithm: algorithm, ukm: ukm)
        return try AES.KeyWrap.unwrap(Data(wrapped), using: kek).withUnsafeBytes { Data($0) }
    }
}
