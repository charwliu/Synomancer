import Foundation
import Security

/// Bounded DER reader for CMS EnvelopedData with issuer-and-serial KeyTrans and KeyAgree
/// recipients. No indefinite lengths, recursive BER, or keychain search.
struct DER {
    var bytes: Data

    mutating func take(_ tag: UInt8) throws -> Data {
        guard bytes.count >= 2, bytes.removeFirst() == tag else { throw PDFObjectError.invalid }
        var size = Int(bytes.removeFirst())
        if size >= 128 {
            let count = size - 128
            guard (1...4).contains(count), bytes.count >= count, bytes.first != 0 else { throw PDFObjectError.invalid }
            size = 0
            for _ in 0..<count { size = size * 256 + Int(bytes.removeFirst()) }
            guard size >= 128 else { throw PDFObjectError.invalid }
        }
        guard size <= bytes.count else { throw PDFObjectError.invalid }
        let result = bytes.prefix(size)
        bytes.removeFirst(size)
        return result
    }

    mutating func sequence(_ tag: UInt8 = 0x30) throws -> DER { try DER(bytes: take(tag)) }

    mutating func keyTransport() throws -> SecKeyAlgorithm {
        let oid = try take(6)
        if oid.elementsEqual([42, 134, 72, 134, 247, 13, 1, 1, 1]) {
            if !bytes.isEmpty { try expect(5, []) }
            return .rsaEncryptionPKCS1
        }
        guard oid.elementsEqual([42, 134, 72, 134, 247, 13, 1, 1, 7]) else { throw PDFObjectError.unsupported }
        // OAEP with an empty label and matching SHA-2/MGF1 parameters.
        func digest(_ field: inout DER) throws -> Data {
            var algorithm = try field.sequence()
            let name = try algorithm.take(6)
            if !algorithm.bytes.isEmpty { try algorithm.expect(5, []) }
            guard algorithm.bytes.isEmpty, field.bytes.isEmpty else { throw PDFObjectError.invalid }
            return name
        }
        var params = try sequence()
        var hash = try params.sequence(0xa0)
        var mask = try params.sequence(0xa1)
        var mgf = try mask.sequence()
        try mgf.expect(6, [42, 134, 72, 134, 247, 13, 1, 1, 8])
        let name = try digest(&hash)
        guard params.bytes.isEmpty, mask.bytes.isEmpty, try digest(&mgf) == name,
              name.dropLast().elementsEqual([96, 134, 72, 1, 101, 3, 4, 2]) else { throw PDFObjectError.unsupported }
        switch name.last {
        case 1: return .rsaEncryptionOAEPSHA256
        case 2: return .rsaEncryptionOAEPSHA384
        case 3: return .rsaEncryptionOAEPSHA512
        default: throw PDFObjectError.unsupported
        }
    }

    mutating func expect(_ tag: UInt8, _ value: [UInt8]) throws {
        guard try take(tag).elementsEqual(value) else { throw PDFObjectError.unsupported }
    }
}

package struct PDFRecipient {
    let id: Data
    private let key: SecKey?
    private let extended: ExtendedKey?

    package init(certificate: SecCertificate, privateKeyPKCS8: Data) throws {
        id = try DER.identifier(certificate)
        extended = try ExtendedKey.privateKey(privateKeyPKCS8, certificate: certificate)
        key = nil
    }

    package init(certificate: SecCertificate, privateKey: SecKey) throws {
        guard let certKey = SecCertificateCopyKey(certificate), let publicKey = SecKeyCopyPublicKey(privateKey),
              let expected = SecKeyCopyExternalRepresentation(certKey, nil),
              let supplied = SecKeyCopyExternalRepresentation(publicKey, nil), CFEqual(expected, supplied)
        else { throw PDFObjectError.protectedDocument }
        id = try DER.identifier(certificate)
        extended = nil
        key = privateKey
    }

    func open(_ envelope: Data) throws -> (grant: Data, secret: Data)? {
        var der = DER(bytes: envelope)
        var info = try der.sequence()
        try info.expect(6, [42, 134, 72, 134, 247, 13, 1, 7, 3])
        var content = try info.sequence(0xa0)
        var body = try content.sequence()
        guard der.bytes.isEmpty, info.bytes.isEmpty, content.bytes.isEmpty else { throw PDFObjectError.invalid }
        guard [Data([0]), Data([2])].contains(try body.take(2)) else { throw PDFObjectError.invalid }
        var recipients = try body.sequence(0x31)
        var match: Data?
        var count = 0
        while !recipients.bytes.isEmpty {
            count += 1
            guard count <= 256 else { throw PDFObjectError.limit }
            if recipients.bytes.first == 161 {
                var entry = try recipients.sequence(161)
                if let value = try Agreement.open(&entry, id: id, key: key, extended: extended) {
                    guard match == nil else { throw PDFObjectError.invalid }
                    match = value
                }
                continue
            }
            var entry = try recipients.sequence()
            try entry.expect(2, [0])
            guard try DER.seq(entry.take(48)) == id else { continue }
            var transport = try entry.sequence()
            if let extended {
                let wrapped = try entry.take(4)
                guard match == nil, entry.bytes.isEmpty else { throw PDFObjectError.invalid }
                match = try extended.decrypt(wrapped, algorithm: transport.bytes)
                continue
            }
            guard let key else { throw PDFObjectError.invalid }
            let algorithm = try transport.keyTransport()
            let wrapped = try entry.take(4)
            guard transport.bytes.isEmpty, entry.bytes.isEmpty, match == nil,
                  wrapped.count == SecKeyGetBlockSize(key), SecKeyIsAlgorithmSupported(key, .decrypt, algorithm),
                  let secret = SecKeyCreateDecryptedData(key, algorithm, wrapped as CFData, nil)
            else { throw PDFObjectError.protectedDocument }
            match = secret as Data
        }
        guard let secret = match else { return nil }
        var encrypted = try body.sequence()
        try encrypted.expect(6, [42, 134, 72, 134, 247, 13, 1, 7, 1])
        var algorithm = try encrypted.sequence()
        let oid = try algorithm.take(6)
        guard oid.count == 9, oid.dropLast().elementsEqual([96, 134, 72, 1, 101, 3, 4, 1]),
              let code = oid.last, let length = [2: 16, 22: 24, 42: 32][Int(code)] else {
            throw PDFObjectError.unsupported
        }
        let iv = try algorithm.take(4), payload = try encrypted.take(0x80)
        guard iv.count == 16, payload.count == 32, algorithm.bytes.isEmpty, encrypted.bytes.isEmpty,
              body.bytes.isEmpty, secret.count == length else { throw PDFObjectError.protectedDocument }
        return (try PDFProtection.openAES(Data(iv) + payload, key: secret), secret)
    }
}
