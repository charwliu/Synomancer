import CryptoKit
import Foundation
import zlib

/// ISO 32000 §7.6. A stream dictionary's strings always follow StrF,
/// independently of the filter selected for its payload.
struct PDFCryptFilters {
    enum Method { case identity, rc4, aes128, aes256, sm4 }
    let strings: Method
    private let streams: Method
    private let embedded: Method
    private let named: [String: Method]
    let metadata: Bool
    let attachmentName: String?

    init(_ fields: PDFDictionary, revision: Int, metadata: Bool) throws {
        let gm = fields["Filter"]?.name == "Synomancer.SM4"
        let pub = gm || fields["Filter"]?.name == "Adobe.PubSec"
        let definitions = fields["CF"]?.dictionary
        let metadataValue = pub ? definitions?[fields["StmF"]?.name ?? ""]?.dictionary?["EncryptMetadata"] : nil
        switch metadataValue?.raw {
        case nil: self.metadata = metadata
        case Data("true".utf8): self.metadata = true
        case Data("false".utf8): self.metadata = false
        default: throw PDFObjectError.invalid
        }
        attachmentName = try Self.attachmentFilter(fields)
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
                  spec["AuthEvent"] == nil || spec["AuthEvent"]?.name == "DocOpen" || name == attachmentName,
                  pub || spec["Recipients"] == nil, let method = spec["CFM"]?.name else {
                throw PDFObjectError.unsupported
            }
            let length: Int
            switch method {
            case "Synomancer.SM4GCM" where gm && revision == 5:
                methods[name] = .sm4
                length = 16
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
            guard spec["Length"] == nil || spec["Length"]?.integer == (pub ? length * 8 : length) else { throw PDFObjectError.unsupported }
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

    static func attachmentFilter(_ fields: PDFDictionary) throws -> String? {
        guard let cf = fields["CF"]?.dictionary,
              cf.values.contains(where: { $0.dictionary?["AuthEvent"]?.name == "EFOpen" }) else { return nil }
        guard cf.count == 1, let name = fields["EFF"]?.name, name != "Identity",
              cf[name]?.dictionary?["AuthEvent"]?.name == "EFOpen",
              fields["StrF"]?.name == "Identity", fields["StmF"]?.name == "Identity"
        else { throw PDFObjectError.unsupported }
        return name
    }

    func stream(type: String?, explicit: String?) throws -> Method {
        if let attachmentName {
            if type == "EmbeddedFile" {
                guard explicit == nil || explicit == attachmentName else { throw PDFObjectError.invalid }
            } else if let explicit, explicit != "Identity" { throw PDFObjectError.invalid }
        }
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
                    container: Bool = false, record: ((String) -> Void)? = nil) throws -> Data {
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
        if let explicit, explicit != "Identity", opening.output.recipient != nil {
            // Flattening a packed object would lose the container's distinct policy.
            guard !container else { throw PDFObjectError.unsupported }
            record?(explicit)
        }
        let payload = try opening.decrypt(bytes, at: ref, method: method, stream: true, type: type, explicit: explicit)
        if opening.filters.attachmentName != nil, type == "EmbeddedFile" {
            try validateAttachment(payload, fields: fields)
        }
        return payload
    }

    // EFOpen has no authenticated content tag. Check the optional PDF file
    // parameters before publishing a new session or re-encrypting a payload.
    private func validateAttachment(_ payload: Data, fields: PDFDictionary) throws {
        guard let params = fields["Params"] else { return }
        let info = try dictionary(params)
        guard let size = info["Size"] else { return }
        guard let expected = try resolve(size).integer, (0...64 << 20).contains(expected) else {
            throw PDFObjectError.limit
        }
        let data: Data
        if let filter = try fields["Filter"].map(resolve) {
            let chain = filter.array ?? [filter]
            guard chain.count == 1, try resolve(chain[0]).name == "FlateDecode" else {
                throw PDFObjectError.unsupported
            }
            var decoded = Data(count: max(1, expected))
            var actual = uLongf(decoded.count)
            let status = decoded.withUnsafeMutableBytes { destination in
                payload.withUnsafeBytes { input in
                    uncompress(destination.bindMemory(to: UInt8.self).baseAddress, &actual,
                               input.bindMemory(to: UInt8.self).baseAddress, uLong(input.count))
                }
            }
            guard status == Z_OK, actual == expected else { throw PDFObjectError.invalid }
            decoded.count = expected
            data = decoded
        } else {
            guard payload.count == expected else { throw PDFObjectError.invalid }
            data = payload
        }
        if let sum = info["CheckSum"] {
            guard try resolve(sum).stringBytes() == Data(Insecure.MD5.hash(data: data)) else {
                throw PDFObjectError.invalid
            }
        }
    }
}

extension PDFObjectStore {
    func insertCrypt(_ name: String, fields: inout PDFDictionary) throws {
        var encoded = Data("<< /Type /CryptFilterDecodeParms /Name ".utf8)
        Self.appendName(name, to: &encoded)
        encoded.append(contentsOf: " >>".utf8)
        var parser = PDFScanner(bytes: encoded)
        let crypt = try parser.value()
        let filter = try fields["Filter"].map(resolve)
        let params = try fields["DecodeParms"].map(resolve)
        let filters = filter.map { $0.array ?? [$0] } ?? []
        let values: [PDFValue]
        var nullParser = PDFScanner(bytes: Data("null".utf8))
        let null = try nullParser.value()
        if let params, params.raw != null.raw {
            values = params.array ?? [params]
            guard values.count == filters.count else { throw PDFObjectError.invalid }
        } else {
            values = Array(repeating: null, count: filters.count)
        }
        var nameParser = PDFScanner(bytes: Data("/Crypt".utf8))
        let selector = try nameParser.value()
        func list(_ values: [PDFValue]) -> PDFValue {
            PDFValue(bytes: Data(), range: 0..<0, kind: .array(values))
        }
        fields["Filter"] = list([selector] + filters)
        fields["DecodeParms"] = list([crypt] + values)
    }
}
