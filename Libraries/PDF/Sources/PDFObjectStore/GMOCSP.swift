import Foundation
internal import OpenSSL

extension GMEnvelope {
    static func x509(_ der: Data) throws -> OpaquePointer {
        guard (1...(1 << 20)).contains(der.count) else { throw PDFObjectError.limit }
        return try der.withUnsafeBytes { raw in
            let start = raw.bindMemory(to: UInt8.self).baseAddress
            var cursor = start
            guard let cert = d2i_X509(nil, &cursor, raw.count) else { throw PDFObjectError.invalid }
            guard cursor == start?.advanced(by: raw.count) else {
                X509_free(cert)
                throw PDFObjectError.invalid
            }
            return cert
        }
    }

    // The response is checked against the same freshly generated request.
    // Only DER crosses the network suspension point.
    package static func requestOCSP(subject: Data, issuer: Data) throws -> Data {
        let leaf = try x509(subject)
        defer { X509_free(leaf) }
        let ca = try x509(issuer)
        defer { X509_free(ca) }
        guard let req = OCSP_REQUEST_new() else { throw PDFObjectError.limit }
        defer { OCSP_REQUEST_free(req) }
        guard let id = OCSP_cert_to_id(EVP_sha256(), leaf, ca) else { throw PDFObjectError.invalid }
        guard OCSP_request_add0_id(req, id) != nil else {
            OCSP_CERTID_free(id)
            throw PDFObjectError.invalid
        }
        guard OCSP_request_add1_nonce(req, nil, 32) == 1 else { throw PDFObjectError.invalid }
        let length = i2d_OCSP_REQUEST(req, nil)
        guard length > 0 else { throw PDFObjectError.invalid }
        var data = Data(count: Int(length))
        let written = data.withUnsafeMutableBytes { raw in
            var cursor = raw.bindMemory(to: UInt8.self).baseAddress
            return i2d_OCSP_REQUEST(req, &cursor)
        }
        guard written == length else { throw PDFObjectError.invalid }
        return data
    }

    package static func verifyOCSP(request: Data, response: Data, path: [Data]) throws {
        guard (2...14).contains(path.count), (1...(1 << 20)).contains(response.count),
              let store = X509_STORE_new() else { throw PDFObjectError.invalid }
        defer { X509_STORE_free(store) }
        var certs = [OpaquePointer]()
        defer { certs.forEach { X509_free($0) } }
        guard let stack = OPENSSL_sk_new_null() else { throw PDFObjectError.limit }
        defer { OPENSSL_sk_free(stack) }
        for der in path {
            let cert = try x509(der)
            certs.append(cert)
            guard OPENSSL_sk_push(stack, UnsafeRawPointer(cert)) > 0 else { throw PDFObjectError.limit }
        }
        guard X509_STORE_add_cert(store, certs[path.count - 1]) == 1,
              let id = OCSP_cert_to_id(EVP_sha256(), certs[0], certs[1]) else { throw PDFObjectError.invalid }
        defer { OCSP_CERTID_free(id) }
        let req = try request.withUnsafeBytes { raw -> OpaquePointer in
            let start = raw.bindMemory(to: UInt8.self).baseAddress
            var cursor = start
            guard let req = d2i_OCSP_REQUEST(nil, &cursor, raw.count) else { throw PDFObjectError.invalid }
            guard cursor == start?.advanced(by: raw.count) else {
                OCSP_REQUEST_free(req)
                throw PDFObjectError.invalid
            }
            return req
        }
        defer { OCSP_REQUEST_free(req) }
        let reply = try response.withUnsafeBytes { raw -> OpaquePointer in
            let start = raw.bindMemory(to: UInt8.self).baseAddress
            var cursor = start
            guard let value = d2i_OCSP_RESPONSE(nil, &cursor, raw.count) else { throw PDFObjectError.invalid }
            guard cursor == start?.advanced(by: raw.count) else {
                OCSP_RESPONSE_free(value)
                throw PDFObjectError.invalid
            }
            return value
        }
        defer { OCSP_RESPONSE_free(reply) }
        guard OCSP_response_status(reply) == OCSP_RESPONSE_STATUS_SUCCESSFUL,
              let basic = OCSP_response_get1_basic(reply) else { throw PDFObjectError.protectedDocument }
        defer { OCSP_BASICRESP_free(basic) }
        var status: Int32 = -1
        var current: OpaquePointer?, next: OpaquePointer?
        guard OCSP_resp_count(basic) == 1,
              OCSP_basic_verify(basic, stack, store, 0) == 1,
              OCSP_check_nonce(req, basic) == 1,
              OCSP_resp_find_status(basic, id, &status, nil, nil, &current, &next) == 1,
              status == V_OCSP_CERTSTATUS_GOOD, let current, let next,
              let produced = OCSP_resp_get0_produced_at(basic),
              ASN1_TIME_compare(current, next) == -1,
              OCSP_check_validity(current, next, 0, 86400) == 1,
              OCSP_check_validity(produced, nil, 0, 86400) == 1,
              let single = OCSP_resp_get0(basic, 0) else { throw PDFObjectError.protectedDocument }
        for index in 0..<OCSP_BASICRESP_get_ext_count(basic) {
            guard X509_EXTENSION_get_critical(OCSP_BASICRESP_get_ext(basic, index)) == 0 else {
                throw PDFObjectError.unsupported
            }
        }
        for index in 0..<OCSP_SINGLERESP_get_ext_count(single) {
            guard X509_EXTENSION_get_critical(OCSP_SINGLERESP_get_ext(single, index)) == 0 else {
                throw PDFObjectError.unsupported
            }
        }
    }
}
