import Foundation
internal import OpenSSL

extension GMEnvelope {
    package struct CRLStatus: Sendable {
        package let scope: Data
        package let number: UInt64?
        package let baseNumber: UInt64?
        package let expires: Date
        package let revoked: Bool
    }

    static func isDelta(_ list: OpaquePointer) -> Bool {
        X509_CRL_get_ext_by_NID(list, NID_delta_crl, -1) >= 0
    }

    static func number(_ list: OpaquePointer, _ nid: Int32) throws -> UInt64? {
        guard X509_CRL_get_ext_by_NID(list, nid, -1) >= 0 else { return nil }
        var critical: Int32 = 0
        guard let raw = X509_CRL_get_ext_d2i(list, nid, &critical, nil) else { throw PDFObjectError.invalid }
        let value = OpaquePointer(raw)
        defer { ASN1_INTEGER_free(value) }
        var n: UInt64 = 0
        guard ASN1_INTEGER_get_uint64(&n, value) == 1, nid != NID_delta_crl || critical == 1
        else { throw PDFObjectError.invalid }
        return n
    }

    static func distributionScope(_ list: OpaquePointer, delegated: Bool = false) throws -> Data {
        let nid = NID_issuing_distribution_point
        let i = X509_CRL_get_ext_by_NID(list, nid, -1)
        guard i >= 0 else { return Data() }
        var critical: Int32 = 0
        guard let raw = X509_CRL_get_ext_d2i(list, nid, &critical, nil) else { throw PDFObjectError.invalid }
        let point = raw.assumingMemoryBound(to: ISSUING_DIST_POINT.self)
        defer { ISSUING_DIST_POINT_free(point) }
        guard critical == 1, !delegated || point.pointee.indirectCRL != 0,
              let octets = X509_EXTENSION_get_data(X509_CRL_get_ext(list, i)),
              let bytes = ASN1_STRING_get0_data(octets), ASN1_STRING_get_length(octets) > 0 else {
            throw PDFObjectError.invalid
        }
        return Data(bytes: bytes, count: Int(ASN1_STRING_get_length(octets)))
    }

    static func inspect(_ list: OpaquePointer, issuer: OpaquePointer, time: OpaquePointer,
                                scoped: Bool = false) throws -> Int {
        guard let key = X509_get0_pubkey(issuer), X509_get_key_usage(issuer) & UInt32(X509v3_KU_CRL_SIGN) != 0,
              X509_NAME_cmp(X509_CRL_get_issuer(list), X509_get_subject_name(issuer)) == 0,
              scoped || X509_CRL_get_ext_by_NID(list, NID_issuing_distribution_point, -1) < 0,
              let last = X509_CRL_get0_lastUpdate(list), (-1...0).contains(ASN1_TIME_compare(last, time)),
              let next = X509_CRL_get0_nextUpdate(list), ASN1_TIME_compare(next, time) == 1,
              X509_CRL_verify(list, key) == 1 else { throw PDFObjectError.protectedDocument }
        var hash: Int32 = 0, scheme: Int32 = 0
        guard OBJ_find_sigid_algs(X509_CRL_get_signature_nid(list), &hash, &scheme) == 1,
              [NID_sm3, NID_sha256, NID_sha384, NID_sha512].contains(hash) else { throw PDFObjectError.unsupported }
        if X509_CRL_get_ext_by_NID(list, NID_authority_key_identifier, -1) >= 0 {
            guard let raw = X509_CRL_get_ext_d2i(list, NID_authority_key_identifier, nil, nil) else {
                throw PDFObjectError.invalid
            }
            let id = raw.assumingMemoryBound(to: AUTHORITY_KEYID.self)
            defer { AUTHORITY_KEYID_free(id) }
            guard X509_check_akid(issuer, id) == X509_V_OK else { throw PDFObjectError.protectedDocument }
        }
        for i in 0..<X509_CRL_get_ext_count(list) {
            let ext = X509_CRL_get_ext(list, i)
            guard X509_EXTENSION_get_critical(ext) == 0 || OBJ_obj2nid(X509_EXTENSION_get_object(ext)) == NID_delta_crl ||
                    (scoped && OBJ_obj2nid(X509_EXTENSION_get_object(ext)) == NID_issuing_distribution_point)
            else { throw PDFObjectError.unsupported }
        }
        // A certificateIssuer applies to subsequent entries too. Validate
        // critical entry extensions before looking up the issuer/serial pair.
        if let entries = X509_CRL_get_REVOKED(list) {
            var indirect = false
            for index in 0..<OPENSSL_sk_num(entries) {
                guard let item = OPENSSL_sk_value(entries, index) else { throw PDFObjectError.invalid }
                let entry = OpaquePointer(item)
                for i in 0..<X509_REVOKED_get_ext_count(entry) {
                    let ext = X509_REVOKED_get_ext(entry, i)
                    if OBJ_obj2nid(X509_EXTENSION_get_object(ext)) == NID_certificate_issuer {
                        guard X509_EXTENSION_get_critical(ext) == 1 else { throw PDFObjectError.invalid }
                        indirect = true
                    } else if X509_EXTENSION_get_critical(ext) != 0 { throw PDFObjectError.unsupported }
                }
            }
            if indirect {
                guard scoped, try !distributionScope(list, delegated: true).isEmpty else { throw PDFObjectError.invalid }
            }
        }
        var days: Int32 = 0, seconds: Int32 = 0
        guard ASN1_TIME_diff(&days, &seconds, time, next) == 1 else { throw PDFObjectError.invalid }
        return Int(days) * 86400 + Int(seconds)
    }

    private static func reason(_ list: OpaquePointer, _ cert: OpaquePointer) throws -> Int? {
        var entry: OpaquePointer?
        guard X509_CRL_get0_by_cert(list, &entry, cert) != 0, let entry else { return nil }
        guard X509_REVOKED_get_ext_by_NID(entry, NID_crl_reason, -1) >= 0 else { return 0 }
        guard let raw = X509_REVOKED_get_ext_d2i(entry, NID_crl_reason, nil, nil) else { throw PDFObjectError.invalid }
        let value = OpaquePointer(raw)
        defer { ASN1_ENUMERATED_free(value) }
        return ASN1_ENUMERATED_get(value)
    }

    static func status(_ lists: [OpaquePointer], subject: OpaquePointer?, issuer: OpaquePointer,
                       instant: Int) throws -> CRLStatus {
        let full = lists.filter { !isDelta($0) }
        guard full.count == 1, lists.count <= 2, let time = ASN1_TIME_set(nil, instant) else {
            throw PDFObjectError.invalid
        }
        defer { ASN1_TIME_free(time) }
        let base = full[0]
        let scope = try distributionScope(base)
        var ttl = try inspect(base, issuer: issuer, time: time, scoped: !scope.isEmpty)
        let baseNumber = try number(base, NID_crl_number)
        var latest = baseNumber
        var state = try subject.flatMap { try reason(base, $0) }
        guard state != Int(CRL_REASON_REMOVE_FROM_CRL) else { throw PDFObjectError.invalid }
        if let delta = lists.first(where: isDelta) {
            guard try distributionScope(delta) == scope else { throw PDFObjectError.invalid }
            ttl = min(ttl, try inspect(delta, issuer: issuer, time: time, scoped: !scope.isEmpty))
            guard let baseNumber, let first = try number(delta, NID_delta_crl),
                  let current = try number(delta, NID_crl_number), first <= baseNumber, baseNumber < current,
                  (0...1).contains(ASN1_TIME_compare(X509_CRL_get0_lastUpdate(delta), X509_CRL_get0_lastUpdate(base)))
            else { throw PDFObjectError.invalid }
            latest = current
            if let subject, let update = try reason(delta, subject) {
                if update == CRL_REASON_REMOVE_FROM_CRL {
                    guard state == nil || state == Int(CRL_REASON_CERTIFICATE_HOLD) else { throw PDFObjectError.invalid }
                    state = nil
                } else { state = update }
            }
        }
        return CRLStatus(scope: scope, number: latest, baseNumber: baseNumber,
                         expires: Date(timeIntervalSince1970: Double(instant + ttl)), revoked: state != nil)
    }

    package static func checkLists(base: Data, delta: Data?, subject: Data?, issuer: Data,
                                   date: Date = Date(), scoped: Bool = false, delegated: Bool = false) throws -> CRLStatus {
        guard let instant = Int(exactly: date.timeIntervalSince1970.rounded(.down)),
              (0...253402300799).contains(instant) else { throw PDFObjectError.invalid }
        let cert = try subject.map(x509)
        defer { X509_free(cert) }
        let ca = try x509(issuer)
        defer { X509_free(ca) }
        let list = try parseCRL(base)
        defer { X509_CRL_free(list) }
        let change = try delta.map(parseCRL)
        defer { X509_CRL_free(change) }
        guard !isDelta(list), change.map(isDelta) ?? true else { throw PDFObjectError.invalid }
        let scope = try distributionScope(list, delegated: delegated)
        guard scoped == !scope.isEmpty, !scoped || subject == nil else { throw PDFObjectError.invalid }
        return try status([list] + [change].compactMap { $0 }, subject: cert, issuer: ca,
                          instant: instant)
    }
}

// OpenSSL selects the applicable full lists, including those used in a
// delegated signer's path. Apply explicit deltas at the entry lookup step,
// even when the certificate has no Freshest CRL URL. Each store and its
// borrowed lists live for one synchronous validation only.
extension GMEnvelope {
    final class DeltaSet {
        private static let slot = CRYPTO_get_ex_new_index(CRYPTO_EX_INDEX_X509_STORE, 0, nil, nil, nil, nil)
        private let instant: Int
        private var pairs = [OpaquePointer: [OpaquePointer]]()

        init(instant: Int) { self.instant = instant }

        func install(store: OpaquePointer, lists: [OpaquePointer], scopes: [Data], keys: [OpaquePointer]) throws {
            for base in lists where !isDelta(base) { pairs[base] = [base] }
            for i in lists.indices where isDelta(lists[i]) {
                let delta = lists[i]
                let name = X509_CRL_get_issuer(delta)
                // selectVersions emits each delta immediately after its base.
                let j = i - 1
                guard j >= 0, !isDelta(lists[j]), scopes[j] == scopes[i],
                      X509_NAME_cmp(name, X509_CRL_get_issuer(lists[j])) == 0,
                      keys.contains(where: {
                    X509_NAME_cmp(name, X509_get_subject_name($0)) == 0 &&
                        (try? status([lists[j], delta], subject: nil, issuer: $0, instant: instant)) != nil
                }) else { throw PDFObjectError.protectedDocument }
                pairs[lists[j]] = [lists[j], delta]
            }
            guard Self.slot >= 0, X509_STORE_set_ex_data(store, Self.slot, Unmanaged.passUnretained(self).toOpaque()) == 1
            else { throw PDFObjectError.limit }
            X509_STORE_set_cert_crl(store) { ctx, base, subject in
                guard let ctx, let base, let subject, let store = X509_STORE_CTX_get0_store(ctx),
                      let raw = X509_STORE_get_ex_data(store, DeltaSet.slot),
                      let issuer = X509_STORE_CTX_get0_current_issuer(ctx) else { return 0 }
                let state = Unmanaged<DeltaSet>.fromOpaque(raw).takeUnretainedValue()
                guard let pair = state.pairs[base],
                      let result = try? status(pair, subject: subject, issuer: issuer, instant: state.instant),
                      !result.revoked else { return 0 }
                return 1
            }
        }
    }
}
