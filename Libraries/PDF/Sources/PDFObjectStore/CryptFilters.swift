import Foundation

/// ISO 32000 §7.6. A stream dictionary's strings always follow StrF,
/// independently of the filter selected for its payload.
struct PDFCryptFilters {
    enum Method { case identity, rc4, aes128, aes256 }
    let strings: Method
    private let streams: Method
    private let embedded: Method
    private let named: [String: Method]
    private let metadata: Bool

    init(_ fields: PDFDictionary, revision: Int, metadata: Bool) throws {
        self.metadata = metadata
        if revision < 4 {
            guard metadata, fields["CF"] == nil, fields["StmF"] == nil, fields["StrF"] == nil,
                  fields["EFF"] == nil else { throw PDFObjectError.unsupported }
            strings = .rc4
            streams = .rc4
            embedded = .rc4
            named = [:]
            return
        }
        guard let filters = fields["CF"]?.dictionary, filters["Identity"] == nil else {
            throw PDFObjectError.unsupported
        }
        var methods: [String: Method] = ["Identity": .identity]
        for (name, value) in filters {
            guard let spec = value.dictionary,
                  spec["AuthEvent"] == nil || spec["AuthEvent"]?.name == "DocOpen",
                  spec["Recipients"] == nil, let method = spec["CFM"]?.name else {
                throw PDFObjectError.unsupported
            }
            let length: Int
            switch method {
            case "None": methods[name] = .identity; continue
            case "V2" where revision == 4:
                methods[name] = .rc4
                length = (fields["Length"]?.integer ?? 40) / 8
            case "AESV2" where revision == 4 && fields["Length"]?.integer == 128:
                methods[name] = .aes128
                length = 16
            case "AESV3" where revision >= 5:
                methods[name] = .aes256
                length = 32
            default: throw PDFObjectError.unsupported
            }
            guard spec["Length"] == nil || spec["Length"]?.integer == length else { throw PDFObjectError.unsupported }
        }
        func selected(_ key: String, default fallback: Method) throws -> Method {
            guard let value = fields[key] else { return fallback }
            guard let name = value.name, let method = methods[name] else { throw PDFObjectError.unsupported }
            return method
        }
        strings = try selected("StrF", default: .identity)
        streams = try selected("StmF", default: .identity)
        embedded = try selected("EFF", default: streams)
        named = methods
    }

    func stream(type: String?, explicit: String?) throws -> Method {
        if let explicit {
            guard let method = named[explicit], metadata || type != "Metadata" || method == .identity
            else { throw PDFObjectError.unsupported }
            return method
        }
        if !metadata && type == "Metadata" { return .identity }
        return type == "EmbeddedFile" ? embedded : streams
    }
}

extension PDFObjectStore {
    /// Consume only a leading Crypt filter. Keep the remaining encoded
    /// payload, filter order and parallel DecodeParms intact for the writer.
    func openStream(_ bytes: Data, at ref: PDFObjectReference, fields: inout PDFDictionary,
                    container: Bool = false) throws -> Data {
        guard let opening else { throw PDFObjectError.invalid }
        func resolved(_ value: PDFValue) throws -> PDFValue {
            // A container cannot depend on one of its own packed members.
            if container, let target = value.reference, isPacked(target) { throw PDFObjectError.invalid }
            return try resolve(value)
        }
        func isNull(_ item: PDFValue) -> Bool {
            item.range.count == 4 && item.raw == Data("null".utf8)
        }
        func tail(_ value: PDFValue, _ entries: [PDFValue]) -> PDFValue? {
            guard entries.count > 1 else { return nil }
            return PDFValue(bytes: value.bytes, range: value.range, kind: .array(Array(entries.dropFirst())))
        }
        var explicit: String?
        if let filter = try fields["Filter"].map(resolved) {
            let values = filter.array ?? [filter]
            for (index, item) in values.enumerated() {
                guard let name = try resolved(item).name else { throw PDFObjectError.invalid }
                guard name == "Crypt" else { continue }
                guard index == 0 else { throw PDFObjectError.unsupported }
                fields["Filter"] = tail(filter, values)
                explicit = "Identity"
                if let params = try fields["DecodeParms"].map(resolved) {
                    fields["DecodeParms"] = nil
                    if isNull(params) { continue }
                    let entries = params.array ?? [params]
                    guard entries.count == values.count, let first = entries.first else { throw PDFObjectError.invalid }
                    let crypt = try resolved(first)
                    if !isNull(crypt) {
                        guard let options = crypt.dictionary,
                              options["Type"] == nil || options["Type"]?.name == "CryptFilterDecodeParms"
                        else { throw PDFObjectError.invalid }
                        if let value = options["Name"] {
                            guard let selector = try resolved(value).name else { throw PDFObjectError.invalid }
                            explicit = selector
                        }
                    }
                    fields["DecodeParms"] = tail(params, entries)
                }
            }
        }
        let type = try fields["Type"].map(resolved)?.name
        let method = try opening.filters.stream(type: type, explicit: explicit)
        return try opening.decrypt(bytes, at: ref, method: method)
    }
}
