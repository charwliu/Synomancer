import Foundation

/// Embedded CMaps. A one-byte code and a two-byte code with a leading
/// zero can have different CIDs and Unicode values. Keep length in the lookup key.
struct CIDEncoding {
    static let single = 1 << 16
    private(set) var cids = [Int: Int]()
    private var lengths = [UInt8](repeating: 0, count: 256)

    mutating func markPredefined() { inherited = false }
    var collection: String?
    var ucs2 = false
    private(set) var vertical = false
    private(set) var identity = false
    private(set) var inherited = false
    private(set) var spaces = [ClosedRange<Int>]()

    init(_ bytes: Data, writingMode: Int? = nil) throws {
        try self.init(layers: [CMapLayer(bytes: bytes, writingMode: writingMode, parentName: nil, hasParentStream: false)])
    }

    init(layers: [CMapLayer]) throws {
        var ranges = Set<Int>()
        for layer in layers { try apply(layer, ranges: &ranges) }
        inherited = identity || collection != nil || layers.count > 1
        if identity {
            spaces = [0...65535]
        } else if inherited {
            spaces.removeAll(keepingCapacity: true)
            for code in ranges.sorted() {
                if let last = spaces.last, last.upperBound + 1 == code, code != Self.single {
                    spaces[spaces.count - 1] = last.lowerBound...code
                } else {
                    spaces.append(code...code)
                }
            }
        }
        guard identity || !cids.isEmpty else { throw PDFUnsupported("empty encoding CMap") }
    }

    private mutating func apply(_ layer: CMapLayer, ranges: inout Set<Int>) throws {
        var mode = layer.writingMode
        var baseName = layer.parentName
        let bytes = layer.bytes
        guard bytes.count <= 4 << 20 else { throw PDFUnsupported("encoding CMap size") }
        try bytes.withUnsafeBytes { raw in
            var lexer = Lexer(data: raw)
            var localRanges = Set<Int>()
            var localCodes = Set<Int>()
            var usedBase = false
            var previous: Operand?
            func code() throws -> Int {
                guard case .bytes(let value) = try lexer.next(), (1...2).contains(value.count)
                else { throw PDFUnsupported("encoding CMap code width") }
                return value.count == 1 ? Self.single + Int(value[0]) : Int(value[0]) * 256 + Int(value[1])
            }
            while let token = try lexer.next() {
                try Task.checkCancellation()
                defer { previous = token }
                if case .name("WMode") = token {
                    guard case .value(let n) = try lexer.next(), let value = Int(exactly: n),
                          value == 0 || value == 1, mode == nil || value == mode else {
                        throw PDFUnsupported("CMap writing mode")
                    }
                    mode = value
                    continue
                }
                guard case .op(let op) = token else { continue }
                switch op {
                case "usecmap":
                    guard !usedBase, case .name(let requested) = previous,
                          requested == baseName || (baseName == nil && !layer.hasParentStream) else {
                        throw PDFUnsupported("conflicting encoding CMap base")
                    }
                    baseName = requested
                    usedBase = true
                    continue
                case "beginbfchar", "beginbfrange": throw PDFUnsupported("unsupported encoding CMap")
                case "begincodespacerange", "begincidchar", "begincidrange": break
                default: continue
                }
                guard case .value(let value) = previous, let count = Int(exactly: value), (0...65536).contains(count)
                else { throw PDFUnsupported("encoding CMap count") }
                for _ in 0..<count {
                    let low = try code()
                    let high = op == "begincidchar" ? low : try code()
                    guard low <= high, low >> 16 == high >> 16 else { throw PDFUnsupported("encoding CMap range") }
                    if op == "begincodespacerange" {
                        spaces.append(low...high)
                        let length: UInt8 = low >= Self.single ? 1 : 2
                        for key in low...high {
                            let prefix = length == 1 ? key & 255 : key >> 8
                            guard lengths[prefix] == 0 || lengths[prefix] == length, localRanges.insert(key).inserted
                            else { throw PDFUnsupported("ambiguous CMap codespace") }
                            lengths[prefix] = length
                        }
                    } else {
                        guard case .value(let n) = try lexer.next(), let start = Int(exactly: n),
                              (0...65535).contains(start), start + high - low <= 65535
                        else { throw PDFUnsupported("encoding CMap CID") }
                        for key in low...high {
                            guard localCodes.insert(key).inserted else { throw PDFUnsupported("duplicate CMap code") }
                            cids[key] = start + key - low
                        }
                    }
                }
                guard case .op(let end) = try lexer.next(), end == "end" + op.dropFirst(5)
                else { throw PDFUnsupported("encoding CMap terminator") }
            }
            if let baseName, !layer.hasParentStream {
                if baseName == "Identity-H" || baseName == "Identity-V" {
                    guard !lengths.contains(1) else { throw PDFUnsupported("ambiguous identity CMap") }
                    identity = true
                    lengths = Array(repeating: 2, count: 256)
                    vertical = baseName == "Identity-V"
                } else {
                    let base = try PredefinedCMap.encoding(baseName)
                    for i in lengths.indices where base.lengths[i] != 0 {
                        guard lengths[i] == 0 || lengths[i] == base.lengths[i] else {
                            throw PDFUnsupported("ambiguous inherited codespace")
                        }
                        lengths[i] = base.lengths[i]
                    }
                    for space in base.spaces { ranges.formUnion(space) }
                    cids.merge(base.cids) { local, _ in local }
                    collection = base.collection
                    ucs2 = base.ucs2
                    vertical = base.vertical
                }
            }
            ranges.formUnion(localRanges)
            guard localCodes.allSatisfy({ identity ? $0 < Self.single : ranges.contains($0) }) else {
                throw PDFUnsupported("encoding outside CMap codespace")
            }
        }
        if let mode { vertical = mode == 1 }
    }

    func cid(_ code: Int) -> Int? {
        cids[code] ?? (identity && (0...65535).contains(code) ? code : nil)
    }

    func length(_ first: UInt8) -> Int { Int(lengths[Int(first)]) }
}

extension PageFont {
    func nextCode(_ bytes: [UInt8], at i: inout Int) throws -> Int {
        let length = simple ? 1 : cidEncoding?.length(bytes[i]) ?? 2
        guard length > 0, i + length <= bytes.count else { throw PDFUnsupported("CID length") }
        let value = length == 1 ? Int(bytes[i]) + (simple ? 0 : CIDEncoding.single)
                                : Int(bytes[i]) * 256 + Int(bytes[i + 1])
        i += length
        if let cidEncoding, cidEncoding.cid(value) == nil { throw PDFUnsupported("unmapped CMap code") }
        return value
    }

    func width(for code: Int) -> Double {
        widths[cidEncoding?.cids[code] ?? code] ?? defaultWidth
    }

    func verticalMetric(for code: Int) -> VerticalMetrics.Entry? {
        verticalMetrics?.metric(cidEncoding?.cids[code] ?? code, width: width(for: code))
    }

    func displacement(for code: Int) -> Double {
        verticalMetric(for: code)?.advance ?? width(for: code)
    }

    func isWordSpace(_ code: Int) -> Bool { simple ? code == 32 : code == CIDEncoding.single + 32 }

    func encodedHex(_ code: Int) -> String {
        String(format: simple || code >= CIDEncoding.single ? "%02X" : "%04X", code & 65535)
    }
}
