import Foundation
import Security

/// Bounded DER reader for CMS EnvelopedData with issuer-and-serial KeyTrans
/// recipients. No indefinite lengths, recursive BER, or keychain search.
private struct DER {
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

struct PDFRecipient {
    private let issuer: Data
    private let serial: Data
    private let key: SecKey

    init(certificate: SecCertificate, privateKey: SecKey) throws {
        guard let certKey = SecCertificateCopyKey(certificate), let publicKey = SecKeyCopyPublicKey(privateKey),
              let expected = SecKeyCopyExternalRepresentation(certKey, nil),
              let supplied = SecKeyCopyExternalRepresentation(publicKey, nil), CFEqual(expected, supplied)
        else { throw PDFObjectError.protectedDocument }
        var der = DER(bytes: SecCertificateCopyData(certificate) as Data)
        var certificateSequence = try der.sequence()
        var tbs = try certificateSequence.sequence()
        if tbs.bytes.first == 0xa0 { _ = try tbs.take(0xa0) }
        serial = try tbs.take(2)
        _ = try tbs.take(0x30)
        issuer = try tbs.take(0x30)
        key = privateKey
    }

    func open(_ envelope: Data) throws -> Data? {
        var der = DER(bytes: envelope)
        var info = try der.sequence()
        try info.expect(6, [42, 134, 72, 134, 247, 13, 1, 7, 3])
        var content = try info.sequence(0xa0)
        var body = try content.sequence()
        guard der.bytes.isEmpty, info.bytes.isEmpty, content.bytes.isEmpty else { throw PDFObjectError.invalid }
        try body.expect(2, [0])
        var recipients = try body.sequence(0x31)
        var match: (Data, SecKeyAlgorithm)?
        var count = 0
        while !recipients.bytes.isEmpty {
            count += 1
            guard count <= 256 else { throw PDFObjectError.limit }
            var entry = try recipients.sequence()
            try entry.expect(2, [0])
            var identifier = try entry.sequence()
            let name = try identifier.take(0x30), number = try identifier.take(2)
            guard identifier.bytes.isEmpty else { throw PDFObjectError.invalid }
            guard name == issuer, number == serial else { continue }
            var transport = try entry.sequence()
            let algorithm = try transport.keyTransport()
            guard transport.bytes.isEmpty, match == nil else { throw PDFObjectError.invalid }
            match = (try entry.take(4), algorithm)
            guard entry.bytes.isEmpty else { throw PDFObjectError.invalid }
        }
        guard let (wrappedKey, transport) = match else { return nil }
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
              body.bytes.isEmpty, wrappedKey.count == SecKeyGetBlockSize(key),
              SecKeyIsAlgorithmSupported(key, .decrypt, transport),
              let secret = SecKeyCreateDecryptedData(key, transport, wrappedKey as CFData, nil) as Data?,
              secret.count == length else { throw PDFObjectError.protectedDocument }
        return try PDFProtection.openAES(Data(iv) + payload, key: secret)
    }
}
