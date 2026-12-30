import CryptoKit
import Foundation
internal import OpenSSL
import Security

/// The private EVP handle lives only as long as the supplied credential.
/// Document sessions retain CMS grants, never caller private keys.
final class ExtendedKey {
    private enum Kind: String, CaseIterable {
        case x25519 = "X25519", x448 = "X448", sm2 = "SM2"
    }
    private let kind: Kind
    private let handle: OpaquePointer
    private static let sm2Encryption = DER.oid([42, 129, 28, 207, 85, 1, 130, 45, 3])

    private init(_ key: OpaquePointer, kind: Kind) {
        self.kind = kind
        handle = key
    }

    deinit { EVP_PKEY_free(handle) }

    static func publicKey(_ certificate: SecCertificate) throws -> ExtendedKey? {
        let bytes = SecCertificateCopyData(certificate) as Data
        guard bytes.count <= 1 << 20 else { throw PDFObjectError.limit }
        return try bytes.withUnsafeBytes { buffer in
            let start = buffer.bindMemory(to: UInt8.self).baseAddress
            var cursor = start
            guard let cert = d2i_X509(nil, &cursor, buffer.count) else { throw PDFObjectError.invalid }
            defer { X509_free(cert) }
            guard cursor == start?.advanced(by: buffer.count),
                  let key = X509_get_pubkey(cert) else { throw PDFObjectError.invalid }
            guard let kind = Kind.allCases.first(where: { EVP_PKEY_is_a(key, $0.rawValue) == 1 }) else {
                EVP_PKEY_free(key)
                return nil
            }
            return ExtendedKey(key, kind: kind)
        }
    }

    static func privateKey(_ bytes: Data, certificate: SecCertificate) throws -> ExtendedKey {
        guard (1...65536).contains(bytes.count), let peer = try publicKey(certificate)
        else { throw PDFObjectError.unsupported }
        return try bytes.withUnsafeBytes { buffer in
            let start = buffer.bindMemory(to: UInt8.self).baseAddress
            var cursor = start
            guard let info = d2i_PKCS8_PRIV_KEY_INFO(nil, &cursor, buffer.count) else { throw PDFObjectError.invalid }
            defer { PKCS8_PRIV_KEY_INFO_free(info) }
            guard cursor == start?.advanced(by: buffer.count), let key = EVP_PKCS82PKEY(info)
            else { throw PDFObjectError.invalid }
            let result = ExtendedKey(key, kind: peer.kind)
            guard EVP_PKEY_is_a(key, peer.kind.rawValue) == 1, EVP_PKEY_eq(peer.handle, key) == 1,
                  let ctx = EVP_PKEY_CTX_new_from_pkey(nil, key, nil) else { throw PDFObjectError.protectedDocument }
            defer { EVP_PKEY_CTX_free(ctx) }
            guard EVP_PKEY_pairwise_check(ctx) == 1 else { throw PDFObjectError.protectedDocument }
            return result
        }
    }

    /// SM2 KeyTrans uses ASN.1 SM2Cipher and the provider's SM3 digest.
    private func transport(_ input: Data, decrypt: Bool) throws -> Data {
        guard kind == .sm2, input.count <= 512, let ctx = EVP_PKEY_CTX_new_from_pkey(nil, handle, nil)
        else { throw PDFObjectError.invalid }
        defer { EVP_PKEY_CTX_free(ctx) }
        let start = decrypt ? EVP_PKEY_decrypt_init : EVP_PKEY_encrypt_init
        let operation = decrypt ? EVP_PKEY_decrypt : EVP_PKEY_encrypt
        guard start(ctx) == 1 else { throw PDFObjectError.unsupported }
        return try input.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var size = 0
            guard operation(ctx, nil, &size, bytes.baseAddress, bytes.count) == 1, (1...512).contains(size)
            else { throw PDFObjectError.protectedDocument }
            var output = Data(count: size)
            let status = output.withUnsafeMutableBytes { out in
                operation(ctx, out.bindMemory(to: UInt8.self).baseAddress, &size, bytes.baseAddress, bytes.count)
            }
            guard status == 1, size <= output.count, !decrypt || [16, 24, 32].contains(size)
            else { throw PDFObjectError.protectedDocument }
            output.count = size
            return output
        }
    }

    static func isSM2Transport(_ algorithm: Data) -> Bool {
        algorithm == sm2Encryption || algorithm == sm2Encryption + Data([5, 0])
    }

    func decrypt(_ bytes: Data, algorithm: Data) throws -> Data {
        guard Self.isSM2Transport(algorithm)
        else { throw PDFObjectError.unsupported }
        return try transport(bytes, decrypt: true)
    }

    private var curve: Data { DER.oid([43, 101, kind == .x25519 ? 110 : 111]) }
    private var length: Int { kind == .x25519 ? 32 : 56 }

    func recipientInfo(_ secret: Data, id: Data) throws -> Data {
        if kind == .sm2 {
            let encrypted = try transport(secret, decrypt: false)
            return DER.seq(DER.zero + id + DER.seq(Self.sm2Encryption) + DER.octets(encrypted))
        }
        guard let ctx = EVP_PKEY_CTX_new_from_name(nil, kind.rawValue, nil) else { throw PDFObjectError.unsupported }
        defer { EVP_PKEY_CTX_free(ctx) }
        var generated: OpaquePointer?
        guard EVP_PKEY_keygen_init(ctx) == 1, EVP_PKEY_keygen(ctx, &generated) == 1, let generated
        else { throw PDFObjectError.protectedDocument }
        let ephemeral = ExtendedKey(generated, kind: kind)
        var count = length
        var point = [UInt8](repeating: 0, count: length)
        guard EVP_PKEY_get_raw_public_key(generated, &point, &count) == 1, count == length
        else { throw PDFObjectError.invalid }
        let ukm = try DER.octets(PDFProtection.random(16))
        let kdf = DER.oid(Agreement.scheme + [kind == .x25519 ? 1 : 3])
        let algorithm = kdf + DER.seq(DER.oid(DER.aes + [kind == .x25519 ? 5 : 45]))
        let kek = try ephemeral.exchange(handle, algorithm: algorithm, ukm: DER.field(160, ukm))
        return try Agreement.recipientInfo(secret, id: id, origin: DER.seq(curve) + DER.field(3, Data([0] + point)),
                                           algorithm: algorithm, ukm: ukm, kek: kek)
    }

    func unwrap(_ wrapped: Data, curve: Data, point: Data, algorithm: Data, ukm: Data) throws -> Data {
        guard kind != .sm2, curve == self.curve, point.count == length + 1, point.first == 0 else {
            throw PDFObjectError.invalid
        }
        let peer = point.dropFirst().withUnsafeBytes { raw in
            EVP_PKEY_new_raw_public_key_ex(nil, kind.rawValue, nil, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
        guard let peer else { throw PDFObjectError.invalid }
        defer { EVP_PKEY_free(peer) }
        let kek = try exchange(peer, algorithm: algorithm, ukm: ukm)
        return try AES.KeyWrap.unwrap(Data(wrapped), using: kek).withUnsafeBytes { Data($0) }
    }

    private func exchange(_ peer: OpaquePointer, algorithm: Data, ukm: Data) throws -> SymmetricKey {
        let (code, size, info) = try Agreement.parameters(algorithm: algorithm, ukm: ukm)
        guard let ctx = EVP_PKEY_CTX_new_from_pkey(nil, handle, nil) else { throw PDFObjectError.unsupported }
        defer { EVP_PKEY_CTX_free(ctx) }
        var secret = [UInt8](repeating: 0, count: length)
        defer { secret.withUnsafeMutableBytes { OPENSSL_cleanse($0.baseAddress, $0.count) } }
        var count = length
        guard EVP_PKEY_derive_init(ctx) == 1, EVP_PKEY_derive_set_peer(ctx, peer) == 1,
              EVP_PKEY_derive(ctx, &secret, &count) == 1, count == length, secret.contains(where: { $0 != 0 }),
              let kdf = EVP_KDF_fetch(nil, "X963KDF", nil) else { throw PDFObjectError.protectedDocument }
        defer { EVP_KDF_free(kdf) }
        guard let derivation = EVP_KDF_CTX_new(kdf) else { throw PDFObjectError.unsupported }
        defer { EVP_KDF_CTX_free(derivation) }
        func parameter(_ name: String, _ bytes: inout [UInt8]) throws {
            let ok = name.withCString { label in
                bytes.withUnsafeMutableBytes { buffer in
                    let value = OSSL_PARAM_construct_octet_string(label, buffer.baseAddress, buffer.count)
                    return EVP_KDF_CTX_set_params(derivation, [value, OSSL_PARAM_construct_end()])
                }
            }
            guard ok == 1 else { throw PDFObjectError.unsupported }
        }
        var shared = Array(info)
        try parameter("key", &secret)
        try parameter("info", &shared)
        var digest = (code == 1 ? "SHA256" : code == 2 ? "SHA384" : "SHA512").utf8CString
        var output = [UInt8](repeating: 0, count: size)
        defer { output.withUnsafeMutableBytes { OPENSSL_cleanse($0.baseAddress, $0.count) } }
        let status = "digest".withCString { label in
            digest.withUnsafeMutableBufferPointer { name in
                let value = OSSL_PARAM_construct_utf8_string(label, name.baseAddress, 0)
                return EVP_KDF_derive(derivation, &output, size, [value, OSSL_PARAM_construct_end()])
            }
        }
        guard status == 1 else { throw PDFObjectError.protectedDocument }
        return SymmetricKey(data: output)
    }
}

extension ExtendedKey {
    var isSM2: Bool { kind == .sm2 }

    func gmRecipient(_ secret: Data, id: Data) throws -> Data {
        let encrypted = try transport(secret, decrypt: false)
        return DER.seq(SignedMAC.version + id + DER.seq(Self.sm2Encryption + Data([5, 0])) + DER.octets(encrypted))
    }

    // Explicit ID avoids dependence on the provider's default SM2 identity.
    func sm2(_ message: Data, verifying signature: Data? = nil) throws -> Data {
        try sm2(GMStream(message), verifying: signature)
    }

    func sm2(_ message: GMStream, verifying signature: Data? = nil) throws -> Data {
        if let signature {
            let verifier = try Verifier(self)
            try message.chunks(verifier.update)
            try verifier.finish(signature)
            return signature
        }
        let signer = try Signer(self)
        try message.chunks(signer.update)
        return try signer.finish()
    }

    final class Signer {
        private let context: OpaquePointer
        init(_ key: ExtendedKey) throws { context = try key.sm2Context(verifying: false) }
        deinit { EVP_MD_CTX_free(context) }

        func update(_ chunk: Data) throws {
            guard chunk.withUnsafeBytes({ EVP_DigestSignUpdate(context, $0.baseAddress, $0.count) }) == 1
            else { throw PDFObjectError.protectedDocument }
        }

        func finish() throws -> Data {
            var size = 80
            var output = [UInt8](repeating: 0, count: size)
            guard EVP_DigestSignFinal(context, &output, &size) == 1,
                  (1...output.count).contains(size) else { throw PDFObjectError.protectedDocument }
            return Data(output.prefix(size))
        }
    }

    private func sm2Context(verifying: Bool) throws -> OpaquePointer {
        guard isSM2, let context = EVP_MD_CTX_new() else { throw PDFObjectError.unsupported }
        var keyContext: OpaquePointer?
        let start = verifying ? EVP_DigestVerifyInit : EVP_DigestSignInit
        guard start(context, &keyContext, EVP_sm3(), nil, handle) == 1, let keyContext,
              EVP_PKEY_CTX_set1_id(keyContext, "1234567812345678", 16) == 1 else {
            EVP_MD_CTX_free(context)
            throw PDFObjectError.protectedDocument
        }
        return context
    }

    final class Verifier {
        private let context: OpaquePointer
        init(_ key: ExtendedKey) throws { context = try key.sm2Context(verifying: true) }
        deinit { EVP_MD_CTX_free(context) }

        func update(_ chunk: Data) throws {
            guard chunk.withUnsafeBytes({ EVP_DigestVerifyUpdate(context, $0.baseAddress, $0.count) }) == 1
            else { throw PDFObjectError.protectedDocument }
        }

        func finish(_ signature: Data) throws {
            let valid = signature.withUnsafeBytes {
                EVP_DigestVerifyFinal(context, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
            }
            guard valid == 1 else { throw PDFObjectError.protectedDocument }
        }
    }
}

package struct PDFSM2Key {
    let certificate: SecCertificate
    let key: ExtendedKey

    package init(certificate: SecCertificate, privateKeyPKCS8: Data) throws {
        self.certificate = certificate
        key = try ExtendedKey.privateKey(privateKeyPKCS8, certificate: certificate)
        guard key.isSM2 else { throw PDFObjectError.unsupported }
    }
}
