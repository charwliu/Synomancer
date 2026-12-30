import CoreGraphics
import Foundation

// Width zero denotes a length-tagged embedded encoding. ToUnicode maps source codes, not CIDs.
struct UnicodeMap {
    var values = [Int: String]()
    private(set) var inherited = false

    static func collection(for name: String) -> String? {
        PredefinedCMap.encodings.values.first { name == "Adobe-\($0)-UCS2" }
    }

    init(_ data: Data, width: Int) throws {
        try self.init(layers: [CMapLayer(bytes: data, writingMode: nil, parentName: nil, hasParentStream: false)], width: width)
    }

    init(layers: [CMapLayer], width: Int) throws {
        var budget = 4 << 20
        inherited = layers.count > 1
        for layer in layers {
            try apply(layer, width: width, budget: &budget)
        }
    }

    private mutating func apply(_ layer: CMapLayer, width: Int, budget: inout Int) throws {
        let data = layer.bytes
        guard data.count <= 4 << 20, (0...2).contains(width) else { throw PDFUnsupported("CMap size") }
        try data.withUnsafeBytes { raw in
            var lexer = Lexer(data: raw)
            func code() throws -> Int {
                guard case .bytes(let bytes) = try lexer.next() else { throw PDFUnsupported("CMap source code") }
                // InDesign may append <0020> to a simple font's one-byte map.
                // Normalize before duplicate detection, never truncate a nonzero prefix.
                if width == 1, bytes.count == 2, bytes[0] == 0 { return Int(bytes[1]) }
                guard width == 0 ? (1...4).contains(bytes.count) : bytes.count == width else {
                    throw PDFUnsupported("CMap code width")
                }
                return width == 0 ? CIDEncoding.key(bytes) : bytes.reduce(0) { $0 * 256 + Int($1) }
            }
            var localCodes = Set<Int>()
            func store(_ key: Int, _ value: String) throws {
                guard values.count < 262_144 || values[key] != nil else { throw PDFUnsupported("ToUnicode entry limit") }
                guard localCodes.insert(key).inserted else { throw PDFUnsupported("CMap mapping") }
                values[key] = value
            }
            func insert(_ key: Int, _ bytes: [UInt8]) throws {
                budget -= bytes.count
                guard budget >= 0, !bytes.isEmpty, bytes.count <= 512, bytes.count.isMultiple(of: 2),
                    let value = String(bytes: bytes, encoding: .utf16BigEndian)
                else { throw PDFUnsupported("CMap mapping") }
                try store(key, value)
            }
            var previous: Operand?
            var usedBase = false
            var base = layer.parentName
            while let token = try lexer.next() {
                try Task.checkCancellation()
                defer { previous = token }
                guard case .op(let op) = token else { continue }
                if op == "usecmap" {
                    guard !usedBase, case .name(let requested) = previous,
                          requested == base || (base == nil && !layer.hasParentStream) else {
                        throw PDFUnsupported("conflicting ToUnicode base")
                    }
                    base = requested
                    usedBase = true
                    continue
                }
                guard op == "beginbfchar" || op == "beginbfrange" else { continue }
                guard case .value(let n) = previous, let count = Int(exactly: n), (0...65536).contains(count) else { throw PDFUnsupported("CMap count") }
                for _ in 0..<count {
                    let low = try code()
                    let high = op == "beginbfchar" ? low : try code()
                    guard high >= low, CIDEncoding.width(high) == CIDEncoding.width(low), high - low <= 65535 else { throw PDFUnsupported("reversed CMap range") }
                    switch try lexer.next() {
                    case .bytes(var bytes):
                        // Some producers emit an identity map for the whole BMP
                        // or in 256-code blocks. Surrogate slots in these blocks
                        // have no standalone scalar. Keep explicit destinations strict.
                        if width != 1, high <= 0xffff, low & 255 == 0, high & 255 == 255,
                           bytes == [UInt8(low >> 8), 0] {
                            budget -= 2 * (high - low + 1)
                            guard budget >= 0 else { throw PDFUnsupported("CMap mapping") }
                            for key in low...high {
                                guard let scalar = Unicode.Scalar(key) else { continue }
                                try store(key, String(scalar))
                            }
                            continue
                        }
                        for key in low...high {
                            try insert(key, bytes)
                            if key != high {
                                // Adobe collection maps contain ranges crossing xxFF.
                                // Carry within the last UTF-16BE unit only.
                                let last = bytes.count - 1
                                if bytes[last] == 255 {
                                    guard bytes[last - 1] < 255 else { throw PDFUnsupported("CMap overflow") }
                                    bytes[last - 1] += 1
                                    bytes[last] = 0
                                } else {
                                    bytes[last] += 1
                                }
                            }
                        }
                    case .array(let items) where op == "beginbfrange" && items.count == high - low + 1:
                        for (offset, item) in items.enumerated() {
                            guard case .bytes(let bytes) = item else { throw PDFUnsupported("CMap array") }
                            try insert(low + offset, bytes)
                        }
                    default: throw PDFUnsupported("CMap destination")
                    }
                }
                guard case .op(let end) = try lexer.next(), end == "end" + op.dropFirst(5) else {
                    throw PDFUnsupported("CMap terminator")
                }
            }
            // The bundled Adobe UCS2 tables map two-byte source codes.
            // A referenced stream takes precedence even if its name is known.
            if !layer.hasParentStream, let base {
                guard width != 1, let collection = Self.collection(for: base) else {
                    throw PDFUnsupported("unavailable ToUnicode base")
                }
                var table = try PredefinedCMap.unicode(collection)
                for (key, value) in values {
                    guard table.count < 262_144 || table[key] != nil else { throw PDFUnsupported("ToUnicode entry limit") }
                    table[key] = value
                }
                values = table
                inherited = true
            }
        }
    }
}

extension PageFont {
    func loadUnicode(_ root: Dict, native: PDFObjectRef? = nil) throws {
        guard unicode == nil else { return }
        if has(root, "ToUnicode") {
            let layers: [CMapLayer]
            if let key = native?["ToUnicode"]?.name ?? name(root, "ToUnicode") {
                // A directly named table has no local overrides. Reuse the
                // inherited-map path so edits embed a self-contained stream.
                layers = [CMapLayer(bytes: Data(), writingMode: nil, parentName: key, hasParentStream: false)]
            } else {
                layers = try native?["ToUnicode"].map(CMapLayer.resolve) ?? CMapLayer.resolve(require(stream(root, "ToUnicode")))
            }
            let map = try UnicodeMap(layers: layers, width: simple ? 1 : cidEncoding == nil ? 2 : 0)
            if let collection = cidCollection, cidEncoding?.sourceEncoding == nil {
                supplementalCIDs = try PredefinedCMap.unicode(collection)
            }
            inheritedUnicode = map.inherited || (cidEncoding?.inherited == true && cidEncoding?.sourceEncoding != nil)
            unicode = map.values
        } else if let collection = cidCollection {
            if let encoding = cidEncoding, let source = encoding.sourceEncoding {
                // Flattening an inherited encoding removes its named base.
                // Persist the source text as well so a reopen cannot mistake
                // an overridden CID for the character it normally represents.
                inheritedUnicode = encoding.inherited
                unicode = encoding.cids.keys.reduce(into: [:]) { result, code in
                    result[code] = source.text(code)
                }
            } else {
                let table = try PredefinedCMap.unicode(collection)
                if let encoding = cidEncoding {
                    var mapped = encoding.identity ? table : [:]
                    for (code, cid) in encoding.cids { mapped[code] = table[cid] }
                    unicode = mapped
                } else {
                    unicode = table
                }
            }
        } else {
            unicode = [:]
        }
    }

    func text(_ code: Int) -> String? {
        if let value = unicode?[code] { return value }
        if simple { return decodedCharacter(code) }

        // A partial ToUnicode overrides individual source codes. Only
        // ordinary mappings can supply missing text, never .notdef ranges
        // or the implicit CID 0 for an unassigned code.
        let cid: Int
        if let mapped = cidEncoding?.cids[code] {
            cid = mapped
        } else if cidEncoding == nil || cidEncoding?.identity == true {
            cid = code
        } else {
            return nil
        }
        guard cid != 0 else { return nil }
        let value: String?
        if let source = cidEncoding?.sourceEncoding {
            value = source.text(code)
        } else {
            value = supplementalCIDs?[cid]
        }
        // Keep the explicit alphabet intact. Materialize only encountered
        // gaps so edits also work in readers that require a complete map.
        if let value, let count = unicode?.count, count < 262_144 {
            unicode?[code] = value
            inheritedUnicode = true
        }
        return value
    }
}
