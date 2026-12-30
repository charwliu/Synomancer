import Foundation
internal import OpenSSL

extension GMEnvelope {
    static func sortedSet(_ values: [Data]) -> Data {
        values.sorted { $0.lexicographicallyPrecedes($1) }.reduce(into: Data()) { $0.append($1) }
    }

    // Values remain opaque ASN.1. No unsigned value supplies trust, a
    // validation date, a digest or an additional verified signer.
    private static func name(_ oid: OpaquePointer) throws -> String {
        var text = [CChar](repeating: 0, count: 256)
        let n = OBJ_obj2txt(&text, Int32(text.count), oid, 1)
        guard n > 0, n < text.count else { throw PDFObjectError.invalid }
        return String(decoding: text.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func oidBytes(_ text: String) throws -> Data {
        guard text.utf8.count < 256, let oid = OBJ_txt2obj(text, 1) else { throw PDFObjectError.invalid }
        defer { ASN1_OBJECT_free(oid) }
        guard try name(oid) == text, let bytes = OBJ_get0_data(oid) else { throw PDFObjectError.invalid }
        return DER.field(6, Data(bytes: bytes, count: OBJ_length(oid)))
    }

    private static func oidName(_ bytes: Data) throws -> String {
        try bytes.withUnsafeBytes { raw in
            let start = raw.bindMemory(to: UInt8.self).baseAddress
            var cursor = start
            guard raw.count <= 256, let oid = d2i_ASN1_OBJECT(nil, &cursor, raw.count)
            else { throw PDFObjectError.invalid }
            defer { ASN1_OBJECT_free(oid) }
            guard cursor == start?.advanced(by: raw.count) else { throw PDFObjectError.invalid }
            return try name(oid)
        }
    }

    private static func value(_ fields: inout DER) throws -> Data {
        guard let tag = fields.bytes.first, tag != 0, tag & 31 != 31 else { throw PDFObjectError.invalid }
        let encoded = try DER.field(tag, fields.take(tag))
        try encoded.withUnsafeBytes { raw in
            let start = raw.bindMemory(to: UInt8.self).baseAddress
            var cursor = start
            guard let object = d2i_ASN1_TYPE(nil, &cursor, raw.count) else { throw PDFObjectError.invalid }
            defer { ASN1_TYPE_free(object) }
            guard cursor == start?.advanced(by: raw.count) else { throw PDFObjectError.invalid }
        }
        return encoded
    }

    static func unsigned(_ attributes: [String: [Data]]) throws -> Data {
        guard !attributes.isEmpty else { return Data() }
        guard attributes.count <= 128 else { throw PDFObjectError.limit }
        var budget = 256 << 10
        var result = [Data]()
        for (oid, values) in attributes {
            guard (1...128).contains(values.count) else { throw PDFObjectError.limit }
            for bytes in values {
                budget -= bytes.count
                guard budget >= 0 else { throw PDFObjectError.limit }
                var item = DER(bytes: bytes)
                _ = try value(&item)
                guard item.bytes.isEmpty else { throw PDFObjectError.invalid }
            }
            result.append(try DER.seq(oidBytes(oid) + DER.field(49, sortedSet(values))))
        }
        let payload = sortedSet(result)
        guard payload.count <= 256 << 10 else { throw PDFObjectError.limit }
        return DER.field(161, payload)
    }

    static func readUnsigned(_ signer: inout DER) throws -> [String: [Data]] {
        guard signer.bytes.first == 161 else { return [:] }
        var attrs = try signer.sequence(161)
        guard (1...(256 << 10)).contains(attrs.bytes.count) else { throw PDFObjectError.limit }
        var result = [String: [Data]]()
        while !attrs.bytes.isEmpty {
            var item = try attrs.sequence()
            let name = try oidName(DER.field(6, item.take(6)))
            var values = try item.sequence(49)
            guard item.bytes.isEmpty, result.count < 128, result[name] == nil, !values.bytes.isEmpty
            else { throw PDFObjectError.invalid }
            var list = [Data]()
            while !values.bytes.isEmpty {
                guard list.count < 128 else { throw PDFObjectError.limit }
                list.append(try value(&values))
            }
            result[name] = list
        }
        return result
    }
}
