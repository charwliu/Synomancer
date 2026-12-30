import Foundation
internal import OpenSSL

extension GMEnvelope {
    // Keep only the issuer name and selection metadata while walking a history.
    // In particular, don't retain every decoded revoked-certificate stack.
    private final class Version {
        let issuer: OpaquePointer
        let scope: Data
        let number: UInt64?
        let base: UInt64?
        let issued: Int
        let der: Data

        init(_ der: Data, list: OpaquePointer, time: OpaquePointer) throws {
            self.der = der
            scope = try distributionScope(list)
            number = try GMEnvelope.number(list, NID_crl_number)
            base = try GMEnvelope.number(list, NID_delta_crl)
            var days: Int32 = 0, seconds: Int32 = 0
            guard let last = X509_CRL_get0_lastUpdate(list),
                  ASN1_TIME_diff(&days, &seconds, time, last) == 1,
                  let name = X509_NAME_dup(X509_CRL_get_issuer(list)) else { throw PDFObjectError.invalid }
            issued = Int(days) * 86400 + Int(seconds)
            issuer = name
        }

        deinit { X509_NAME_free(issuer) }

        func sameGroup(_ other: Version) -> Bool {
            scope == other.scope && X509_NAME_cmp(issuer, other.issuer) == 0
        }

        func precedes(_ other: Version) -> Bool {
            let order = X509_NAME_cmp(issuer, other.issuer)
            if order != 0 { return order < 0 }
            if scope != other.scope { return scope.lexicographicallyPrecedes(other.scope) }
            return (number ?? 0) < (other.number ?? 0)
        }
    }

    // RFC 5280 §5.2.4: deltas are cumulative relative to the indicated
    // minimum base. Replaying all intermediate deltas would resurrect holds.
    static func selectVersions(_ values: [Data], time: OpaquePointer, signer: OpaquePointer? = nil,
                               fullCount: Int? = nil) throws -> [Data] {
        var versions = [Version]()
        for (index, der) in values.enumerated() {
            try Task.checkCancellation()
            let list = try parseCRL(der)
            defer { X509_CRL_free(list) }
            let item = try Version(der, list: list, time: time)
            if let signer, let fullCount {
                guard (index < fullCount) == (item.base == nil), item.number != nil, item.issued <= 0,
                      versions.first?.sameGroup(item) ?? true, let last = X509_CRL_get0_lastUpdate(list)
                else { throw PDFObjectError.invalid }
                // Authenticate even obsolete downloads. Freshness of the
                // winning pair is checked against the actual validation date.
                _ = try inspect(list, issuer: signer, time: last, scoped: !item.scope.isEmpty)
            }
            if item.issued <= 0 { versions.append(item) }
        }
        versions.sort { $0.precedes($1) }
        var selected = [Data]()
        var start = 0
        while start < versions.count {
            var end = start
            var full: Version?
            var latest = versions[start]
            while end < versions.count, versions[start].sameGroup(versions[end]) {
                let current = versions[end]
                if end > start, current.der != latest.der {
                    guard let a = latest.number, let b = current.number, a < b, current.issued >= latest.issued
                    else { throw PDFObjectError.protectedDocument }
                }
                if let minimum = current.base {
                    guard let n = current.number, minimum < n else { throw PDFObjectError.invalid }
                } else { full = current }
                latest = current
                end += 1
            }
            guard let full else { throw PDFObjectError.protectedDocument }
            selected.append(full.der)
            if let minimum = latest.base {
                guard let n = full.number, n >= minimum else { throw PDFObjectError.protectedDocument }
                selected.append(latest.der)
            }
            start = end
        }
        return selected
    }

    package static func currentLists(full: [Data], deltas: [Data], issuer: Data, date: Date) throws -> (Data, Data?) {
        let signer = try x509(issuer)
        defer { X509_free(signer) }
        guard let instant = Int(exactly: date.timeIntervalSince1970.rounded(.down)),
              let time = ASN1_TIME_set(nil, instant) else { throw PDFObjectError.invalid }
        defer { ASN1_TIME_free(time) }
        let selected = try selectVersions(full + deltas, time: time, signer: signer, fullCount: full.count)
        guard let base = selected.first else { throw PDFObjectError.invalid }
        return (base, selected.count == 2 ? selected[1] : nil)
    }
}
