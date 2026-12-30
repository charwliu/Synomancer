import Foundation
import zlib

package typealias PDFDictionary = [String: PDFValue]

extension PDFValue {
    package var integer: Int? {
        if case .integer(let n) = kind { return n }
        return nil
    }
    package var reference: PDFObjectReference? {
        if case .reference(let r) = kind { return r }
        return nil
    }
    package var name: String? {
        if case .name(let key) = kind { return key }
        return nil
    }
    package var dictionary: PDFDictionary? {
        if case .dictionary(let d) = kind { return d }
        return nil
    }
    package var array: [PDFValue]? {
        if case .array(let a) = kind { return a }
        return nil
    }
}

private func integer(_ token: String) throws -> Int {
    guard let n = Int(token), n >= 0 else { throw PDFObjectError.invalid }
    return n
}

/// All borrowed slices and object caches belong to one immutable source.
/// A store is confined to the editing transaction that created it.
package final class PDFObjectStore {
    enum Location: Equatable {
        case free
        case direct(Int, Int)
        case packed(Int, Int)
    }
    private var locations = [Int: Location]()
    private var groups = [Int: (Data, [(Int, Int)])]()
    // Set only after the trailer and owner credential have been verified.
    // XRef streams are always clear, even in an encrypted document.
    private(set) var opening: PDFOpening?
    package var authenticatedProtection: PDFProtection? { opening?.output }

    func encryptionFields() throws -> PDFDictionary {
        guard let encryption = trailer["Encrypt"], groups.isEmpty,
              encryption.reference.map({ !isPacked($0) }) ?? true else { throw PDFObjectError.invalid }
        return try dictionary(encryption)
    }

    func authenticate(ownerPassword: PDFCredential) throws -> PDFProtection {
        let fields = try encryptionFields()
        guard fields["KDFSalt"] == nil || fields["R"]?.integer == 6 else { throw PDFObjectError.invalid }
        let handler = try PDFProtection.owner(fields, password: ownerPassword,
                                              id: trailer["ID"]?.array?.first?.stringBytes())
        try verifyIntegrity(handler.output)
        opening = handler
        return handler.output
    }

    private func verifyIntegrity(_ security: PDFProtection) throws {
        if let mac = security.mac {
            try mac.verify(self)
        } else if trailer["AuthCode"] != nil || (security.permissions & 4096 == 0 && security.isPublicKey) {
            throw PDFObjectError.protectedDocument
        }
    }

    func prepare(recipient: [PDFRecipient]?) throws -> PDFProtection {
        let fields = try encryptionFields()
        guard let version = fields["V"]?.integer, [1, 2, 4, 5].contains(version),
              let handler = fields["Filter"]?.name, ["Adobe.PubSec", "Standard", "Synomancer.SM4"].contains(handler) else {
            throw PDFObjectError.unsupported
        }
        let filters = try PDFCryptFilters(fields, revision: version, metadata: fields["EncryptMetadata"]?.raw != Data("false".utf8))
        var security: PDFProtection
        if let recipient {
            security = try PDFProtection(recipient: PublicKeySecurity(fields, filters: filters, recipients: recipient))
            if let salt = fields["KDFSalt"] {
                guard let handler = security.recipient, handler.key.count == 32 else { throw PDFObjectError.unsupported }
                security.mac = try PDFMAC(key: handler.key, salt: salt.stringBytes())
            }
            try verifyIntegrity(security)
        } else {
            guard filters.attachmentName != nil, fields["KDFSalt"] == nil, trailer["AuthCode"] == nil else { throw PDFObjectError.invalid }
            security = .preview
        }
        security.attachmentName = filters.attachmentName
        opening = PDFOpening(output: security, filters: filters, legacy: nil, preview: recipient == nil)
        return security
    }

    func isPacked(_ ref: PDFObjectReference) -> Bool {
        if case .packed = locations[ref.number] { return true }
        return false
    }

    private var budget = 128 << 20
    private var remainingEntries = 2_000_000
    package private(set) var trailer = PDFDictionary()
    package var catalogReference: PDFObjectReference? { trailer["Root"]?.reference }
    package let source: Data
    private let previous: Int
    private var usesXRefStream = false
    private var next = 0
    private var changes = [PDFObjectReference: Data]()
    private var changeBytes = 0
    package private(set) var pages = [PDFObjectReference]()

    /// Inspect only the original permissions dictionary. Never return an
    /// editable store for encrypted bytes or interpret encrypted page content.
    package static func permitsHighQualityPrint(_ input: Data, identifiers: [Data]?) throws -> Bool {
        let index = try PDFObjectStore(input, permissionsOnly: true)
        if let identifiers {
            guard let ids = index.trailer["ID"]?.array, ids.count == 2,
                  try ids.map({ try $0.stringBytes() }) == identifiers else { return false }
        }
        guard let encryption = index.trailer["Encrypt"] else { return false }
        let fields = try index.dictionary(encryption)
        guard fields["Filter"]?.name == "Standard", let revision = fields["R"]?.integer,
              (3...6).contains(revision), let flags = fields["P"]?.integer else { return false }
        // PDF standard security handler, Table 22, permission bits 3 and 12.
        return flags & 0x804 == 0x804
    }

    /// A read index has no writer allocation state. Signature and form
    /// restrictions are checked separately by the editing initializer.
    package static func reading(_ data: Data) throws -> PDFObjectStore {
        let store = try PDFObjectStore(data, permissionsOnly: true)
        guard store.trailer["Encrypt"] == nil, store.trailer["AuthCode"] == nil else {
            throw PDFObjectError.protectedDocument
        }
        return store
    }

    package static func authenticatedIndex(_ data: Data, credential: PDFCredential) throws -> PDFObjectStore {
        let index = try PDFObjectStore(data, permissionsOnly: true)
        do {
            _ = try index.authenticate(ownerPassword: credential)
        } catch {
            guard let encoded = credential.pdfDocEncoding(for: data) else { throw error }
            _ = try index.authenticate(ownerPassword: encoded)
        }
        return index
    }

    package func stringBytes(_ value: PDFValue, owner: PDFObjectReference?, limit: Int) throws -> Data {
        let bytes = try value.stringBytes(limit: limit)
        guard let opening, let owner, !isPacked(owner) else { return bytes }
        return try opening.decrypt(bytes, at: owner, method: opening.filters.strings)
    }

    package func streamPayload(_ ref: PDFObjectReference, value: PDFValue) throws -> (Data, PDFDictionary) {
        guard var fields = value.dictionary, var bytes = try encodedStream(ref, value: value) else {
            throw PDFObjectError.invalid
        }
        if opening != nil { bytes = try openStream(bytes, at: ref, fields: &fields) }
        return (bytes, fields)
    }

    package func metadata(_ ref: PDFObjectReference, value: PDFValue) throws -> (Data, Bool) {
        let (bytes, fields) = try streamPayload(ref, value: value)
        guard let filter = fields["Filter"] else { return (bytes, false) }
        let decoded = try resolve(filter)
        let single = decoded.array?.count == 1 ? decoded.array?.first : decoded
        guard single?.name == "FlateDecode", fields["DecodeParms"] == nil else { throw PDFObjectError.unsupported }
        return (bytes, true)
    }

    package convenience init(_ input: Data) throws {
        try self.init(input, permissionsOnly: false)
    }

    // Copy the immutable index and authenticated opening only. Decompressed
    // groups, traversal budgets and pending edits belong to the new reader.
    package init(readingCopy original: PDFObjectStore) {
        source = original.source
        previous = original.previous
        locations = original.locations
        trailer = original.trailer
        opening = original.opening
        usesXRefStream = original.usesXRefStream
        next = original.next
        pages = original.pages
    }

    init(_ input: Data, permissionsOnly: Bool) throws {
        source = input.startIndex == 0 ? input : Data(input)
        guard source.starts(with: "%PDF-".utf8), source.count <= 1 << 30,
            let start = source.range(
                of: Data("startxref".utf8), options: .backwards,
                in: max(0, source.count - 32768)..<source.count)?.upperBound
        else {
            throw PDFObjectError.invalid
        }
        var end = PDFScanner(bytes: source, cursor: start)
        previous = try integer(end.token())
        var offset: Int? = previous
        var seen = Set<Int>()
        while let current = offset {
            try Task.checkCancellation()
            guard current > 0, current < source.count, seen.count < 128, seen.insert(current).inserted else {
                throw PDFObjectError.invalid
            }
            let fields = try directory(at: current)
            guard permissionsOnly || fields["Encrypt"] == nil else { throw PDFObjectError.protectedDocument }
            trailer.merge(fields) { recent, _ in recent }
            if let prev = fields["Prev"] {
                guard let n = prev.integer else { throw PDFObjectError.invalid }
                if n >= current {
                    guard try isLinearizedPair(first: current, main: n) else { throw PDFObjectError.invalid }
                }
                offset = n
            } else {
                offset = nil
            }
        }
        guard let size = trailer["Size"]?.integer, (1...10_000_000).contains(size),
            (locations.keys.max() ?? 0) < size, let root = trailer["Root"]
        else { throw PDFObjectError.invalid }
        if permissionsOnly { return }
        next = size
        let catalog = try dictionary(root)
        guard catalog["Perms"] == nil else { throw PDFObjectError.protectedDocument }
        // A signature field can be present without SigFlags. Never append
        // to a document unless the entire form tree is understood.
        var fieldBudget = 100_000
        func verifyFields(_ value: PDFValue, depth: Int) throws {
            guard depth < 64, let children = try resolve(value).array else { throw PDFObjectError.invalid }
            for entry in children {
                fieldBudget -= 1
                guard fieldBudget >= 0 else { throw PDFObjectError.limit }
                let field = try dictionary(entry)
                if let type = field["FT"] {
                    guard let tag = try resolve(type).name, tag != "Sig" else { throw PDFObjectError.protectedDocument }
                }
                if let kids = field["Kids"] { try verifyFields(kids, depth: depth + 1) }
            }
        }
        if let form = catalog["AcroForm"] {
            let fields = try dictionary(form)
            if let roots = fields["Fields"] { try verifyFields(roots, depth: 0) }
            guard fields["XFA"] == nil, fields["SigFlags"] == nil || fields["SigFlags"]?.integer == 0 else {
                throw PDFObjectError.protectedDocument
            }
        }
        guard let tree = catalog["Pages"] else { throw PDFObjectError.invalid }
        var visited = Set<PDFObjectReference>()
        func visit(_ item: PDFValue, depth: Int) throws {
            guard depth < 64, let ref = item.reference, visited.count < 100_000,
                visited.insert(ref).inserted
            else { throw PDFObjectError.invalid }
            let node = try dictionary(item)
            switch node["Type"]?.name {
            case "Page": pages.append(ref)
            case "Pages":
                guard let child = node["Kids"], let children = try resolve(child).array else {
                    throw PDFObjectError.invalid
                }
                let before = pages.count
                for kid in children { try visit(kid, depth: depth + 1) }
                guard node["Count"]?.integer == pages.count - before else { throw PDFObjectError.invalid }
            default: throw PDFObjectError.invalid
            }
        }
        try visit(tree, depth: 0)
        guard !pages.isEmpty else { throw PDFObjectError.invalid }
    }

    // A linearized first-page directory points forward to the main directory.
    // /T may address its first entry rather than the xref keyword. Require the
    // linearization dictionary immediately before the first-page directory.
    private func isLinearizedPair(first: Int, main: Int) throws -> Bool {
        guard first < main, first < 4096, main < source.count else { return false }
        var header = PDFScanner(bytes: Data(source.prefix(first)))
        _ = try integer(header.token())
        guard try header.token() == "0", try header.token() == "obj",
              let fields = try header.value().dictionary, fields["Linearized"] != nil,
              let length = fields["L"]?.integer, length <= source.count, main < length,
              let target = fields["T"]?.integer, target >= main - 1, target < length, target - main <= 64,
              try header.token() == "endobj" else { return false }
        return source[header.cursor..<first].allSatisfy { [0, 9, 10, 12, 13, 32].contains($0) }
    }

    private func directory(at offset: Int, supplement: Bool = false) throws -> PDFDictionary {
        var scanner = PDFScanner(bytes: source, cursor: offset)
        let first = try scanner.token()
        // Some classic trailers retain /Type /XRef after conversion.
        if offset == previous { usesXRefStream = first != "xref" }
        if first == "xref" {
            guard !supplement else { throw PDFObjectError.invalid }
            var table = [Int: Location]()
            while true {
                let head = try scanner.token()
                if head == "trailer" { break }
                let start = try integer(head)
                let count = try integer(scanner.token())
                guard start < 10_000_000, count <= remainingEntries else { throw PDFObjectError.limit }
                remainingEntries -= count
                for n in start..<(start + count) {
                    let position = try integer(scanner.token())
                    let generation = try integer(scanner.token())
                    let flag = try scanner.token()
                    guard generation <= 65535, flag == "n" || flag == "f" else { throw PDFObjectError.invalid }
                    if locations[n] == nil, table[n] == nil {
                        table[n] = flag == "n" ? .direct(position, generation) : .free
                    }
                }
            }
            guard var d = try scanner.value().dictionary else { throw PDFObjectError.invalid }
            // Newer revisions win over both parts of a hybrid section. Within
            // this revision the stream overrides classic placeholders, including
            // free entries for compressed objects. Only the table owns /Prev.
            if let pointer = d.removeValue(forKey: "XRefStm") {
                guard let position = pointer.integer, position > 0, position < offset,
                      let size = d["Size"]?.integer else { throw PDFObjectError.invalid }
                let extra = try directory(at: position, supplement: true)
                guard let streamSize = extra["Size"]?.integer, streamSize <= size,
                      extra["Encrypt"] == nil,
                      extra["Root"] == nil || (extra["Root"]?.reference != nil &&
                          extra["Root"]?.reference == d["Root"]?.reference)
                else { throw PDFObjectError.unsupported }
            }
            if locations.isEmpty { locations = table }
            else { locations.merge(table) { recent, _ in recent } }
            return d
        }
        _ = try integer(first)
        guard try integer(scanner.token()) == 0, try scanner.token() == "obj",
            let d = try scanner.value().dictionary, d["Type"]?.name == "XRef", d["XRefStm"] == nil,
            let size = d["Size"]?.integer, (1...10_000_000).contains(size),
            let widths = d["W"]?.array, widths.count == 3
        else { throw PDFObjectError.invalid }
        let w = widths.compactMap(\.integer)
        guard w.count == 3, w.allSatisfy({ (0...8).contains($0) }), w[1] > 0 else { throw PDFObjectError.invalid }
        let ranges: [Int]
        if let index = d["Index"] {
            guard let a = index.array, a.count.isMultiple(of: 2) else { throw PDFObjectError.invalid }
            ranges = a.compactMap(\.integer)
            guard ranges.count == a.count else { throw PDFObjectError.invalid }
        } else {
            ranges = [0, size]
        }
        let data = try stream(d, scanner: &scanner)
        var pos = 0
        func field(_ width: Int) throws -> Int {
            guard pos + width <= data.count else { throw PDFObjectError.invalid }
            var value = 0
            for _ in 0..<width {
                guard value <= Int.max >> 8 else { throw PDFObjectError.invalid }
                value = value << 8 | Int(data[pos])
                pos += 1
            }
            return value
        }
        for i in stride(from: 0, to: ranges.count, by: 2) {
            let start = ranges[i]
            let count = ranges[i + 1]
            guard start >= 0, (0...remainingEntries).contains(count), start <= size - count else {
                throw PDFObjectError.limit
            }
            remainingEntries -= count
            for n in start..<(start + count) {
                let type = w[0] == 0 ? 1 : try field(w[0])
                let a = try field(w[1])
                let b = try field(w[2])
                guard locations[n] == nil else { continue }
                switch type {
                case 0: locations[n] = .free
                case 1: locations[n] = .direct(a, b)
                case 2: locations[n] = .packed(a, b)
                default: throw PDFObjectError.unsupported
                }
            }
        }
        guard pos == data.count else { throw PDFObjectError.invalid }
        return d
    }

    private func stream(_ fields: PDFDictionary, scanner: inout PDFScanner, group: Int? = nil) throws -> Data {
        var d = fields
        guard let size = d["Length"] else { throw PDFObjectError.invalid }
        let lengthValue: PDFValue
        if group != nil, let ref = size.reference {
            guard !isPacked(ref) else { throw PDFObjectError.invalid }
            lengthValue = try object(ref)
        } else { lengthValue = size }
        guard let length = lengthValue.integer, (0...32 << 20).contains(length),
            try scanner.token() == "stream", scanner.cursor < source.count
        else { throw PDFObjectError.invalid }
        let eol = source[scanner.cursor]
        guard eol == 13 || eol == 10 else { throw PDFObjectError.invalid }
        scanner.cursor += 1
        if eol == 13, scanner.cursor < source.count, source[scanner.cursor] == 10 { scanner.cursor += 1 }
        let start = scanner.cursor
        scanner.cursor += length
        guard scanner.cursor <= source.count, try scanner.token() == "endstream",
            try scanner.token() == "endobj"
        else { throw PDFObjectError.invalid }
        var bytes = source[start..<(start + length)]
        if let group, opening != nil {
            bytes = try openStream(bytes, at: PDFObjectReference(number: group, generation: 0), fields: &d, container: true)
        }
        if d["Filter"] == nil {
            guard bytes.count <= budget else { throw PDFObjectError.limit }
            budget -= bytes.count
            return Data(bytes)
        }
        func single(_ value: PDFValue?) throws -> PDFValue? {
            guard let array = value?.array else { return value }
            guard array.count == 1 else { throw PDFObjectError.unsupported }
            return array[0]
        }
        guard try single(d["Filter"])?.name == "FlateDecode" else { throw PDFObjectError.unsupported }
        let params = try single(d["DecodeParms"])
        let parameters = params?.dictionary
        if let params, parameters == nil, params.raw != Data("null".utf8) { throw PDFObjectError.unsupported }
        let limit = min(budget, 32 << 20)
        var capacity = min(limit, max(4096, length * 3))
        while capacity > 0 {
            var result = Data(count: capacity)
            var actual = uLongf(capacity)
            let status = result.withUnsafeMutableBytes { dest in
                bytes.withUnsafeBytes { src in
                    uncompress(
                        dest.bindMemory(to: UInt8.self).baseAddress, &actual,
                        src.bindMemory(to: UInt8.self).baseAddress, uLong(bytes.count))
                }
            }
            if status == Z_OK {
                result.count = Int(actual)
                budget -= result.count
                guard let parameters else { return result }
                return try Self.undoPredictor(result, parameters: parameters)
            }
            guard status == Z_BUF_ERROR, capacity < limit else { throw PDFObjectError.invalid }
            capacity = min(limit, capacity * 2)
        }
        throw PDFObjectError.limit
    }

    private static func undoPredictor(_ bytes: Data, parameters: PDFDictionary) throws -> Data {
        func parameter(_ key: String, _ fallback: Int) throws -> Int {
            guard let value = parameters[key] else { return fallback }
            guard let n = value.integer else { throw PDFObjectError.invalid }
            return n
        }
        let predictor = try parameter("Predictor", 1)
        if predictor == 1 { return bytes }
        guard (10...15).contains(predictor), try parameter("Colors", 1) == 1,
              try parameter("BitsPerComponent", 8) == 8 else { throw PDFObjectError.unsupported }
        let width = try parameter("Columns", 1)
        guard (1...65536).contains(width), bytes.count.isMultiple(of: width + 1) else {
            throw PDFObjectError.invalid
        }
        var output = Data()
        output.reserveCapacity(bytes.count)
        for start in stride(from: 0, to: bytes.count, by: width + 1) {
            if start.isMultiple(of: 1024) { try Task.checkCancellation() }
            let filter = bytes[start]
            guard filter <= 4 else { throw PDFObjectError.invalid }
            for column in 0..<width {
                let i = output.count
                let left = column == 0 ? 0 : Int(output[i - 1])
                let up = start == 0 ? 0 : Int(output[i - width])
                let prediction: Int
                switch filter {
                case 0: prediction = 0
                case 1: prediction = left
                case 2: prediction = up
                case 3: prediction = (left + up) / 2
                default:
                    let corner = column == 0 || start == 0 ? 0 : Int(output[i - width - 1])
                    let p = left + up - corner
                    let a = abs(p - left), b = abs(p - up), c = abs(p - corner)
                    prediction = a <= b && a <= c ? left : b <= c ? up : corner
                }
                output.append(bytes[start + column + 1] &+ UInt8(prediction))
            }
        }
        return output
    }

    private func header(_ n: Int, _ generation: Int) throws -> PDFScanner {
        guard case .direct(let offset, let stored) = locations[n], stored == generation, offset > 0,
            offset < source.count
        else {
            throw PDFObjectError.invalid
        }
        var scanner = PDFScanner(bytes: source, cursor: offset)
        guard try integer(scanner.token()) == n, try integer(scanner.token()) == generation,
            try scanner.token() == "obj"
        else { throw PDFObjectError.invalid }
        return scanner
    }

    package func object(_ ref: PDFObjectReference) throws -> PDFValue {
        try Task.checkCancellation()
        switch locations[ref.number] {
        case .direct:
            var scanner = try header(ref.number, ref.generation)
            return try scanner.value()
        case .packed(let group, let index):
            guard ref.generation == 0 else { throw PDFObjectError.invalid }
            if groups[group] == nil {
                var scanner = try header(group, 0)
                guard let d = try scanner.value().dictionary, d["Type"]?.name == "ObjStm",
                    let count = d["N"]?.integer, (1...65536).contains(count),
                    let first = d["First"]?.integer
                else { throw PDFObjectError.invalid }
                let bytes = try stream(d, scanner: &scanner, group: group)
                guard first >= 0, first < bytes.count else { throw PDFObjectError.invalid }
                var reader = PDFScanner(bytes: bytes)
                var pairs = [(Int, Int)]()
                for _ in 0..<count {
                    let key = try integer(reader.token())
                    let offset = try integer(reader.token())
                    guard reader.cursor <= first, offset < bytes.count - first,
                        first + offset > (pairs.last?.1 ?? -1)
                    else { throw PDFObjectError.invalid }
                    pairs.append((key, first + offset))
                }
                groups[group] = (bytes, pairs)
            }
            guard let (data, pairs) = groups[group], pairs.indices.contains(index), pairs[index].0 == ref.number else {
                throw PDFObjectError.invalid
            }
            var scanner = PDFScanner(bytes: data, cursor: pairs[index].1)
            let value = try scanner.value()
            guard index + 1 == pairs.count || scanner.cursor <= pairs[index + 1].1 else { throw PDFObjectError.invalid }
            return value
        default: throw PDFObjectError.invalid
        }
    }

    /// Copy encoded bytes verbatim, including binary data resembling PDF tokens.
    /// Object streams hold ordinary values only, never nested streams.
    package func encodedStream(_ ref: PDFObjectReference, value: PDFValue, trueType: Bool = false) throws -> Data? {
        guard case .direct = locations[ref.number], let fields = value.dictionary else { return nil }
        var cursor = PDFScanner(bytes: source, cursor: value.range.upperBound)
        let token = try cursor.token()
        if token == "endobj" { return nil }
        // Some window exports omit Length on raw FontFile2 streams.
        // Length1 is the byte count only when no decoding is needed.
        let rawFont = trueType && fields["Filter"] == nil && fields["DecodeParms"] == nil
            && fields["Length2"] == nil && fields["Length3"] == nil
        let recovered = fields["Length"] == nil && rawFont
        guard token == "stream", fields["F"] == nil, let size = fields[recovered ? "Length1" : "Length"],
              let count = try resolve(size).integer, (0...64 << 20).contains(count),
              cursor.cursor < source.count else { throw PDFObjectError.invalid }
        let eol = source[cursor.cursor]
        guard eol == 10 || eol == 13 else { throw PDFObjectError.invalid }
        cursor.cursor += 1
        if eol == 13, cursor.cursor < source.count, source[cursor.cursor] == 10 { cursor.cursor += 1 }
        let start = cursor.cursor
        guard count <= source.count - start else { throw PDFObjectError.invalid }
        cursor.cursor += count
        if recovered {
            guard count > 0, cursor.cursor < source.count else { throw PDFObjectError.invalid }
            // Each legacy window rewrite can append another line ending.
            let limit = min(cursor.cursor + 16, source.count)
            while cursor.cursor < limit, source[cursor.cursor] == 13 || source[cursor.cursor] == 10 {
                cursor.cursor += 1
            }
            guard source[cursor.cursor...].starts(with: "endstream".utf8) else { throw PDFObjectError.invalid }
        }
        guard try cursor.token() == "endstream", try cursor.token() == "endobj" else { throw PDFObjectError.invalid }
        return Data(source[start..<(start + count)])
    }

    /// A repair may only add direct lengths to existing raw font streams.
    /// Compare the effective xref maps as well as the immutable file prefix.
    package func verifyFontRepair(of base: PDFObjectStore) throws {
        guard source.count > base.source.count, source.count - base.source.count <= 64 << 20,
              source.starts(with: base.source), previous >= base.source.count,
              trailer["Prev"]?.integer == base.previous, locations.count == base.locations.count,
              pages == base.pages, trailer["Root"]?.reference == base.trailer["Root"]?.reference,
              trailer["Size"]?.integer == base.trailer["Size"]?.integer,
              Set(trailer.keys).subtracting(["Prev"]) == Set(base.trailer.keys).subtracting(["Prev"])
        else { throw PDFObjectError.invalid }
        if let id = trailer["ID"] {
            guard let ids = id.array, ids.count == 2, let old = base.trailer["ID"]?.array,
                  try ids.map({ try $0.stringBytes() }) == old.map({ try $0.stringBytes() }) else {
                throw PDFObjectError.invalid
            }
        }
        for (key, value) in trailer where !["Prev", "ID"].contains(key) {
            guard value.raw == base.trailer[key]?.raw else { throw PDFObjectError.invalid }
        }
        var repaired = 0
        var remaining = 64 << 20
        for (number, location) in locations where location != base.locations[number] {
            try Task.checkCancellation()
            guard case .direct(let offset, let generation) = location, (base.source.count..<previous).contains(offset),
                  case .direct(_, generation) = base.locations[number], repaired < 4096 else { throw PDFObjectError.invalid }
            let ref = PDFObjectReference(number: number, generation: generation)
            let old = try base.object(ref)
            let updated = try object(ref)
            guard let fields = old.dictionary, var replacement = updated.dictionary,
                  let length = replacement.removeValue(forKey: "Length")?.integer,
                  length >= 4, length <= remaining,
                  fields.mapValues(\.raw) == replacement.mapValues(\.raw),
                  let bytes = try encodedStream(ref, value: updated), bytes.count == length
            else { throw PDFObjectError.invalid }
            remaining -= length
            if fields.count == 1, fields["Length1"]?.integer == length {
                guard bytes.starts(with: [0, 1, 0, 0]) || bytes.starts(with: "true".utf8) else { throw PDFObjectError.invalid }
            } else {
                guard fields.count == 1, fields["Subtype"]?.name == "CIDFontType0C",
                      bytes.starts(with: [1, 0, 4]), let last = bytes.last, last != 10, last != 13 else { throw PDFObjectError.invalid }
            }
            var reader = PDFScanner(bytes: base.source, cursor: old.range.upperBound)
            guard try reader.token() == "stream", reader.cursor < base.source.count else { throw PDFObjectError.invalid }
            if base.source[reader.cursor] == 13 { reader.cursor += 1 }
            guard reader.cursor < base.source.count, base.source[reader.cursor] == 10 else { throw PDFObjectError.invalid }
            reader.cursor += 1
            guard base.source[reader.cursor...].starts(with: bytes) else { throw PDFObjectError.invalid }
            reader.cursor += length
            let start = reader.cursor
            while reader.cursor < base.source.count, reader.cursor - start < 16,
                  [10, 13].contains(base.source[reader.cursor]) { reader.cursor += 1 }
            guard reader.cursor > start, base.source[reader.cursor...].starts(with: "endstream".utf8),
                  try reader.token() == "endstream", try reader.token() == "endobj" else { throw PDFObjectError.invalid }
            repaired += 1
        }
        guard repaired > 0 else { throw PDFObjectError.invalid }
    }

    /// Legacy stamp appearances can point to a raw TrueType program with
    /// Length1 alone. Append a corrected stream without altering the source.
    package func repairStampFonts(_ annotation: PDFDictionary) throws {
        guard let ap = annotation["AP"], let normal = try dictionary(ap)["N"],
              let resources = try resolve(normal).dictionary?["Resources"],
              let fontList = try resolve(resources).dictionary?["Font"],
              let fonts = try resolve(fontList).dictionary else { return }
        guard fonts.count <= 4096 else { throw PDFObjectError.limit }
        for font in fonts.values {
            guard let descriptor = try resolve(font).dictionary?["FontDescriptor"],
                  let ref = try resolve(descriptor).dictionary?["FontFile2"]?.reference,
                  changes[ref] == nil else { continue }
            let program = try object(ref)
            guard let fields = program.dictionary, fields["Length"] == nil, fields["Length1"] != nil,
                  let bytes = try encodedStream(ref, value: program, trueType: true) else { continue }
            var body = try Self.encode(fields, replacing: ["Length": Data(String(bytes.count).utf8)])
            body.append(Data("\nstream\n".utf8))
            body.append(bytes)
            body.append(Data("\nendstream".utf8))
            try replace(ref, with: body)
        }
    }

    package func resolve(_ value: PDFValue) throws -> PDFValue {
        if let ref = value.reference { return try object(ref) }
        return value
    }

    package func dictionary(_ value: PDFValue) throws -> PDFDictionary {
        guard let result = try resolve(value).dictionary else { throw PDFObjectError.invalid }
        return result
    }

    package func allocate() throws -> PDFObjectReference {
        guard next < 10_000_000 else { throw PDFObjectError.limit }
        defer { next += 1 }
        return PDFObjectReference(number: next, generation: 0)
    }

    package func replace(_ ref: PDFObjectReference, with bytes: Data) throws {
        guard changes[ref] == nil, bytes.count <= (64 << 20) - changeBytes else { throw PDFObjectError.limit }
        changes[ref] = bytes
        changeBytes += bytes.count
    }

    // Never overwrite an existing object in place. It may also be referenced
    // by an unrelated dictionary in the document graph.
    package func replacingInfo(_ updates: [String: Data], removing keys: Set<String>) throws -> Data {
        var fields = try trailer["Info"].map { try dictionary($0) } ?? [:]
        for key in keys { fields.removeValue(forKey: key) }
        let ref = try allocate()
        try replace(ref, with: Self.encode(fields, replacing: updates))
        return try export(info: ref)
    }

    package func export(info: PDFObjectReference? = nil) throws -> Data {
        if changes.isEmpty { return source }
        guard source.count + changeBytes <= (1 << 30) - (2 << 20) else { throw PDFObjectError.limit }
        var result = source
        result.append(10)
        let refs = changes.keys.sorted { $0.number < $1.number }
        let packed = usesXRefStream
        var xref = "xref\n"
        var index = ""
        var binary = Data()
        func locate(_ id: Int, _ generation: Int, _ position: Int) {
            if packed {
                index += "\(id) 1 "
                binary.append(1)
                withUnsafeBytes(of: UInt32(position).bigEndian) { binary.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt16(generation).bigEndian) { binary.append(contentsOf: $0) }
            } else {
                xref += "\(id) 1\n" + String(format: "%010lld %05lld n \n", Int64(position), Int64(generation))
            }
        }
        for ref in refs {
            try Task.checkCancellation()
            locate(ref.number, ref.generation, result.count)
            result.append(Data("\(ref.number) \(ref.generation) obj\n".utf8))
            result.append(changes[ref]!)
            result.append(Data("\nendobj\n".utf8))
        }
        let offset = result.count
        // Keep the original cross-reference representation. Apple's reader
        // does not follow a classic /Prev chain into compressed object streams.
        if packed {
            guard next < 10_000_000 else { throw PDFObjectError.limit }
            locate(next, 0, offset)
            result.append(
                Data(
                    "\(next) 0 obj\n<< /Type /XRef /Size \(next+1) /Prev \(previous) /W [1 4 2] /Index [\(index)] /Length \(binary.count)"
                        .utf8))
        } else {
            result.append(Data("\(xref)trailer\n<< /Size \(next) /Prev \(previous)".utf8))
        }
        for key in ["Root", "Info", "ID"] {
            if key == "Info", let info {
                result.append(Data(" /Info \(info.token)".utf8))
            } else if let value = trailer[key] {
                result.append(Data(" /\(key) ".utf8))
                result.append(value.raw)
            }
        }
        result.append(Data(" >>\n".utf8))
        if packed {
            result.append(Data("stream\n".utf8))
            result.append(binary)
            result.append(Data("\nendstream\nendobj\n".utf8))
        }
        result.append(Data("startxref\n\(offset)\n%%EOF\n".utf8))
        return result
    }
}

extension PDFObjectStore {
    /// Serialize a dictionary without reinterpreting unknown string encodings.
    static func appendName(_ key: String, to bytes: inout Data) {
        bytes.append(47)
        for c in key.utf8 {
            if (33...126).contains(c), ![35, 37, 40, 41, 47, 60, 62, 91, 93, 123, 125].contains(c) {
                bytes.append(c)
            } else {
                bytes.append(Data(String(format: "#%02X", c).utf8))
            }
        }
    }

    package static func encode(_ fields: PDFDictionary, replacing: [String: Data]) throws -> Data {
        var bytes = Data("<<".utf8)
        for key in Set(fields.keys).union(replacing.keys).sorted() {
            bytes.append(32)
            appendName(key, to: &bytes)
            bytes.append(32)
            if let value = replacing[key] {
                bytes.append(value)
            } else if let value = fields[key] {
                bytes.append(value.raw)
            }
            guard bytes.count <= 32 << 20 else { throw PDFObjectError.limit }
        }
        bytes.append(Data(" >>".utf8))
        return bytes
    }
}
