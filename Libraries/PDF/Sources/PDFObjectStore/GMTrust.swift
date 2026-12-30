import Foundation
internal import OpenSSL
import Security

extension GMEnvelope {
    package typealias Signer = (key: PDFSM2Key, attributes: [String: [Data]])
    package typealias Signing = (signers: [Signer], certificates: [SecCertificate], crls: [Data])
    package typealias Policy = (pins: [SecCertificate], anchors: [SecCertificate]?, crls: [Data], date: Date, online: Bool)
    package typealias SignerInfo = (certificate: SecCertificate, path: [SecCertificate], attributes: [String: [Data]])
    package typealias Result = (data: Data, signers: [SignerInfo])

    // The store is always private. No system roots, network fetches or
    // container-provided trust anchors. The untrusted stack borrows its keys.
    static func validate(_ leaf: SecCertificate, intermediates: [SecCertificate], anchors: [SecCertificate],
                         crls: [Data], date: Date, online: Bool, rechecking: Bool = false) throws -> [SecCertificate] {
        guard (1...32).contains(anchors.count), online || (1...32).contains(crls.count),
              let instant = Int(exactly: date.timeIntervalSince1970.rounded(.down)),
              (0...253402300799).contains(instant), let store = X509_STORE_new()
        else { throw PDFObjectError.protectedDocument }
        defer { X509_STORE_free(store) }
        var keys = [OpaquePointer]()
        defer { keys.forEach { X509_free($0) } }
        let certificates = [leaf] + intermediates + anchors
        guard let stack = OPENSSL_sk_new_null() else { throw PDFObjectError.limit }
        defer { OPENSSL_sk_free(stack) }
        for (index, cert) in certificates.enumerated() {
            let key = try x509(SecCertificateCopyData(cert) as Data)
            keys.append(key)
            if index == 0 {
                if rechecking { continue }
                let signing = UInt32(X509v3_KU_DIGITAL_SIGNATURE | X509v3_KU_NON_REPUDIATION)
                guard X509_check_ca(key) == 0, X509_get_key_usage(key) & signing != 0 else {
                    throw PDFObjectError.protectedDocument
                }
            } else if index <= intermediates.count {
                guard OPENSSL_sk_push(stack, UnsafeRawPointer(key)) > 0 else { throw PDFObjectError.limit }
            } else {
                guard X509_check_ca(key) > 0, X509_STORE_add_cert(store, key) == 1 else {
                    throw PDFObjectError.protectedDocument
                }
            }
        }
        var budget = 8 << 20
        var lists = [OpaquePointer]()
        defer { lists.forEach { X509_CRL_free($0) } }
        guard let time = ASN1_TIME_set(nil, instant) else { throw PDFObjectError.invalid }
        defer { ASN1_TIME_free(time) }
        let deltas = DeltaSet(instant: instant)
        defer { withExtendedLifetime(deltas) {} }
        var scopes = [Data]()
        for der in online ? [] : crls {
            budget -= der.count
            guard budget >= 0 else { throw PDFObjectError.limit }
            let list = try parseCRL(der)
            lists.append(list)
            let scope = try distributionScope(list)
            guard let last = X509_CRL_get0_lastUpdate(list), (-1...0).contains(ASN1_TIME_compare(last, time)),
                  let next = X509_CRL_get0_nextUpdate(list), ASN1_TIME_compare(next, time) == 1,
                  !zip(lists, scopes).contains(where: {
                      $1 == scope &&
                      isDelta($0) == isDelta(list) && X509_NAME_cmp(X509_CRL_get_issuer($0), X509_CRL_get_issuer(list)) == 0
                  }), isDelta(list) || X509_STORE_add_crl(store, list) == 1 else { throw PDFObjectError.protectedDocument }
            scopes.append(scope)
        }
        // Store lookup by subject name alone cannot discover an indirect
        // issuer. Also expose the complete borrowed stack to the verifier.
        guard let candidates = OPENSSL_sk_new_null() else { throw PDFObjectError.limit }
        defer { OPENSSL_sk_free(candidates) }
        for list in lists where !isDelta(list) {
            guard OPENSSL_sk_push(candidates, UnsafeRawPointer(list)) > 0 else { throw PDFObjectError.limit }
        }
        let hasDelta = lists.contains(where: isDelta)
        let scoped = scopes.contains(where: { !$0.isEmpty })
        if scoped && hasDelta {
            try deltas.install(store: store, lists: lists, scopes: scopes, keys: keys)
        }
        guard let ctx = X509_STORE_CTX_new() else { throw PDFObjectError.limit }
        defer { X509_STORE_CTX_free(ctx) }
        guard X509_STORE_CTX_init(ctx, store, keys[0], stack) == 1,
              let params = X509_STORE_CTX_get0_param(ctx) else { throw PDFObjectError.invalid }
        X509_VERIFY_PARAM_set_time(params, instant)
        X509_VERIFY_PARAM_set_depth(params, 12)
        X509_VERIFY_PARAM_set_auth_level(params, 2)
        var flags = X509_V_FLAG_X509_STRICT
        if scoped {
            X509_STORE_CTX_set0_crls(ctx, candidates)
            flags |= X509_V_FLAG_EXTENDED_CRL_SUPPORT
        }
        if !online && (scoped || !hasDelta) { flags |= X509_V_FLAG_CRL_CHECK | X509_V_FLAG_CRL_CHECK_ALL }
        guard X509_VERIFY_PARAM_set_flags(params, UInt(flags)) == 1, X509_verify_cert(ctx) == 1,
              let chain = X509_STORE_CTX_get0_chain(ctx) else { throw PDFObjectError.protectedDocument }
        let path = try (0..<OPENSSL_sk_num(chain)).map { position -> Int in
            guard let item = OPENSSL_sk_value(chain, position),
                  let index = keys.firstIndex(where: { X509_cmp($0, OpaquePointer(item)) == 0 })
            else { throw PDFObjectError.invalid }
            return index
        }
        guard path.count >= 2 else { throw PDFObjectError.invalid }
        if hasDelta && !scoped {
            for (child, parent) in zip(path, path.dropFirst()) {
                let issuer = keys[parent]
                let matching = lists.filter { X509_NAME_cmp(X509_CRL_get_issuer($0), X509_get_subject_name(issuer)) == 0 }
                guard try !status(matching, subject: keys[child], issuer: issuer, instant: instant).revoked
                else { throw PDFObjectError.protectedDocument }
            }
        }
        return path.map { certificates[$0] }
    }

    // Recheck only an already authenticated path, with its own anchor and
    // caller-selected CRL signers. OpenSSL checks delegated paths, distribution
    // points, certificateIssuer inheritance and combined reason coverage.
    package static func checkScoped(path: [Data], delegates: [Data], lists: [Data]) throws {
        func certificate(_ der: Data) throws -> SecCertificate {
            guard let cert = SecCertificateCreateWithData(nil, der as CFData) else { throw PDFObjectError.invalid }
            return cert
        }
        guard path.count >= 2 else { throw PDFObjectError.invalid }
        let chain = try path.map(certificate)
        let actual = try validate(chain[0], intermediates: Array(chain.dropFirst().dropLast()) + delegates.map(certificate),
                                  anchors: [chain.last!], crls: lists, date: Date(), online: false, rechecking: true)
        guard actual.map({ SecCertificateCopyData($0) as Data }) == path else { throw PDFObjectError.invalid }
    }

    static func parseCRL(_ bytes: Data) throws -> OpaquePointer {
        try bytes.withUnsafeBytes { raw in
            let start = raw.bindMemory(to: UInt8.self).baseAddress
            var cursor = start
            guard let list = d2i_X509_CRL(nil, &cursor, raw.count) else { throw PDFObjectError.invalid }
            guard cursor == start?.advanced(by: raw.count) else {
                X509_CRL_free(list)
                throw PDFObjectError.invalid
            }
            return list
        }
    }

    static func checkCRL(_ bytes: Data) throws { X509_CRL_free(try parseCRL(bytes)) }
}
