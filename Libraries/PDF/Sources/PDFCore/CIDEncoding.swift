import Foundation

/// Embedded CMap keys preserve leading zeroes. Keep existing one- and
/// two-byte keys and tag longer codes above the full UInt32 source value.
struct CIDEncoding {
    static let single = 1 << 16
    private static let tags = [0, single, 0, 3 << 32, 4 << 32]

    static func key(_ bytes: [UInt8]) -> Int {
        tags[bytes.count] + bytes.reduce(0) { $0 * 256 + Int($1) }
    }

    static func width(_ key: Int) -> Int {
        key < single ? 2 : key >> 32 == 0 ? 1 : key >> 32
    }

    static func raw(_ key: Int) -> Int { key - tags[width(key)] }

    private(set) var cids = [Int: Int]()
    struct NotDef {
        let range: ClosedRange<Int>
        let cid: Int
    }
    private(set) var notDef = [NotDef]()
    var mappingCost: Int { cids.count * 40 + notDef.capacity * MemoryLayout<NotDef>.stride }

    private var lengths = [UInt8](repeating: 0, count: 256)

    mutating func markPredefined() { inherited = false }
    var collection: String?
    enum SourceEncoding {
        case ucs2, utf8, utf16, utf32

        // A vertical variant or an alternate Unicode spelling may share a
        // CID with another character. Decode the original bytes, not the CID.
        func text(_ key: Int) -> String? {
            let value = CIDEncoding.raw(key), width = CIDEncoding.width(key)
            switch self {
            case .ucs2, .utf32:
                guard width == (self == .ucs2 ? 2 : 4), let scalar = Unicode.Scalar(value) else { return nil }
                return String(scalar)
            case .utf8, .utf16:
                let text = withUnsafeBytes(of: UInt32(value).bigEndian) {
                    String(bytes: $0.suffix(width), encoding: self == .utf8 ? .utf8 : .utf16BigEndian)
                }
                guard let text, text.unicodeScalars.count == 1 else { return nil }
                return text
            }
        }
    }
    var sourceEncoding: SourceEncoding?
    private(set) var vertical = false
    private(set) var identity = false
    private(set) var inherited = false
    private(set) var spaces = [ClosedRange<Int>]()

    init(_ bytes: Data, writingMode: Int? = nil) throws {
        try self.init(layers: [CMapLayer(bytes: bytes, writingMode: writingMode, parentName: nil, hasParentStream: false)])
    }

    init(layers: [CMapLayer]) throws {
        for layer in layers { try apply(layer) }
        inherited = identity || collection != nil || layers.count > 1
        for range in spaces {
            let offset = Self.width(range.lowerBound) - 1
            let first = Self.raw(range.lowerBound) >> (8 * offset)
            let last = Self.raw(range.upperBound) >> (8 * offset)
            for prefix in first...last { lengths[prefix] |= 1 << offset }
        }
        guard identity || !cids.isEmpty || !notDef.isEmpty else { throw PDFUnsupported("empty encoding CMap") }
    }

    /// Merge inherited intervals without enumerating the possible codes.
    /// Project each prefix onto four bytes to detect ambiguous lengths.
    private mutating func mergeSpaces(_ local: [ClosedRange<Int>]) throws {
        var previous: Int?
        for range in local.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let previous, previous >= range.lowerBound { throw PDFUnsupported("overlapping codespace") }
            previous = range.upperBound
        }
        var merged = [ClosedRange<Int>]()
        for range in (spaces + local).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, Self.width(last.lowerBound) == Self.width(range.lowerBound),
               range.lowerBound <= last.upperBound + 1 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        let prefixes = merged.map { range -> ClosedRange<Int> in
            let shift = 8 * (4 - Self.width(range.lowerBound))
            return (Self.raw(range.lowerBound) << shift)...(((Self.raw(range.upperBound) + 1) << shift) - 1)
        }.sorted { $0.lowerBound < $1.lowerBound }
        for (left, right) in zip(prefixes, prefixes.dropFirst()) where left.overlaps(right) {
            throw PDFUnsupported("ambiguous CMap codespace")
        }
        spaces = merged
    }

    private func contains(_ code: Int, through end: Int? = nil) -> Bool {
        var left = 0, right = spaces.count
        while left < right {
            let mid = (left + right) / 2
            if spaces[mid].upperBound < code { left = mid + 1 } else { right = mid }
        }
        return left < spaces.count && spaces[left].contains(code) && spaces[left].contains(end ?? code)
    }

    // Keep constant-CID ranges compact even for a full four-byte codespace.
    // Local definitions cut holes in inherited ranges. Ordinary CID mappings
    // remain separate and always win, regardless of declaration order.
    private mutating func mergeNotDef(_ entries: [NotDef]) throws {
        guard !entries.isEmpty else { return }
        var merged = entries.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var previous = -1
        for item in merged {
            guard item.range.lowerBound > previous, contains(item.range.lowerBound, through: item.range.upperBound) else {
                throw PDFUnsupported("overlapping or out-of-space notdef mapping")
            }
            previous = item.range.upperBound
        }
        let count = merged.count
        var index = 0
        for parent in notDef {
            try Task.checkCancellation()
            var start = parent.range.lowerBound
            let end = parent.range.upperBound
            while index < count, merged[index].range.lowerBound <= end {
                let range = merged[index].range
                if range.lowerBound > start {
                    merged.append(NotDef(range: start...(range.lowerBound - 1), cid: parent.cid))
                }
                start = max(start, range.upperBound + 1)
                if range.upperBound > end { break }
                index += 1
            }
            if start <= end { merged.append(NotDef(range: start...end, cid: parent.cid)) }
        }
        guard merged.count <= 262_144 else { throw PDFUnsupported("notdef range limit") }
        if merged.count > count { merged.sort { $0.range.lowerBound < $1.range.lowerBound } }
        notDef = merged
    }

    private mutating func apply(_ layer: CMapLayer) throws {
        var mode = layer.writingMode
        var baseName = layer.parentName
        let bytes = layer.bytes
        guard bytes.count <= 4 << 20 else { throw PDFUnsupported("encoding CMap size") }
        try bytes.withUnsafeBytes { raw in
            var lexer = Lexer(data: raw)
            var localRanges = [ClosedRange<Int>]()
            var localNotDef = [NotDef]()
            var localCodes = Set<Int>()
            var usedBase = false
            var previous: Operand?
            func code() throws -> Int {
                guard case .bytes(let value) = try lexer.next(), (1...4).contains(value.count)
                else { throw PDFUnsupported("encoding CMap code width") }
                return Self.key(value)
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
                case "begincodespacerange", "begincidchar", "begincidrange", "beginnotdefchar", "beginnotdefrange": break
                default: continue
                }
                guard case .value(let value) = previous, let count = Int(exactly: value), (0...65536).contains(count)
                else { throw PDFUnsupported("encoding CMap count") }
                for _ in 0..<count {
                    let low = try code()
                    let high = op.hasSuffix("char") ? low : try code()
                    guard low <= high, Self.width(low) == Self.width(high) else { throw PDFUnsupported("encoding CMap range") }
                    if op == "begincodespacerange" {
                        localRanges.append(low...high)
                    } else {
                        guard case .value(let n) = try lexer.next(), let start = Int(exactly: n),
                              (0...65535).contains(start) else { throw PDFUnsupported("encoding CMap CID") }
                        if op == "beginnotdefchar" || op == "beginnotdefrange" {
                            guard localNotDef.count < 262_144 else { throw PDFUnsupported("notdef range limit") }
                            localNotDef.append(NotDef(range: low...high, cid: start))
                            continue
                        }
                        guard start + high - low <= 65535 else { throw PDFUnsupported("encoding CMap CID") }
                        for key in low...high {
                            guard cids.count < 262_144 || cids[key] != nil else { throw PDFUnsupported("CMap entry limit") }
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
                    identity = true
                    spaces.append(0...65535)
                    vertical = baseName == "Identity-V"
                } else {
                    let base = try PredefinedCMap.encoding(baseName)
                    spaces += base.spaces
                    notDef = base.notDef
                    cids.merge(base.cids) { local, _ in local }
                    collection = base.collection
                    sourceEncoding = base.sourceEncoding
                    vertical = base.vertical
                }
            }
            guard cids.count <= 262_144 else { throw PDFUnsupported("CMap entry limit") }
            // GBK2K distinguishes two and four bytes by the second byte.
            // Split its rectangular prefix ranges before numeric overlap checks.
            let long = Self.key([0x81, 0x30, 0x81, 0x30])...Self.key([0xfe, 0x39, 0xfe, 0x39])
            if let shortIndex = localRanges.firstIndex(of: 0x8140...0xfefe),
               let longIndex = localRanges.firstIndex(of: long) {
                for index in [shortIndex, longIndex].sorted(by: >) {
                    let range = localRanges.remove(at: index)
                    let shift = 8 * (Self.width(range.lowerBound) - 1)
                    for prefix in 0x81...0xfe {
                        let low = range.lowerBound + ((prefix - 0x81) << shift)
                        let high = range.upperBound - ((0xfe - prefix) << shift)
                        localRanges.append(low...high)
                    }
                }
            }
            try mergeSpaces(localRanges)
            try mergeNotDef(localNotDef)
            guard localCodes.allSatisfy({ contains($0) }) else {
                throw PDFUnsupported("encoding outside CMap codespace")
            }
        }
        if let mode { vertical = mode == 1 }
    }

    func cid(_ code: Int) -> Int? {
        if let cid = cids[code] { return cid }
        if identity && (0...65535).contains(code) { return code }
        var left = 0, right = notDef.count
        while left < right {
            let mid = (left + right) / 2
            if notDef[mid].range.upperBound < code { left = mid + 1 } else { right = mid }
        }
        guard left < notDef.count, notDef[left].range.contains(code) else { return nil }
        return notDef[left].cid
    }

    func length(_ first: UInt8) -> Int {
        let mask = lengths[Int(first)]
        return mask.nonzeroBitCount == 1 ? mask.trailingZeroBitCount + 1 : 0
    }

    func nextCode(_ bytes: [UInt8], at i: inout Int) throws -> Int {
        let mask = lengths[Int(bytes[i])]
        var value = 0
        for offset in 0..<min(4, bytes.count - i) {
            value = value * 256 + Int(bytes[i + offset])
            if mask & (1 << offset) == 0 { continue }
            let code = Self.tags[offset + 1] + value
            if cid(code) != nil {
                i += offset + 1
                return code
            }
        }
        throw PDFUnsupported("truncated or unmapped CMap code")
    }
}

extension PageFont {
    func nextCode(_ bytes: [UInt8], at i: inout Int) throws -> Int {
        if let cidEncoding { return try cidEncoding.nextCode(bytes, at: &i) }
        let length = simple ? 1 : 2
        guard i + length <= bytes.count else { throw PDFUnsupported("CID length") }
        defer { i += length }
        return simple ? Int(bytes[i]) : Int(bytes[i]) * 256 + Int(bytes[i + 1])
    }

    func width(for code: Int) -> Double {
        widths[cidEncoding?.cid(code) ?? code] ?? defaultWidth
    }

    func verticalMetric(for code: Int) -> VerticalMetrics.Entry? {
        verticalMetrics?.metric(cidEncoding?.cid(code) ?? code, width: width(for: code))
    }

    func displacement(for code: Int) -> Double {
        verticalMetric(for: code)?.advance ?? width(for: code)
    }

    func isWordSpace(_ code: Int) -> Bool { simple ? code == 32 : code == CIDEncoding.single + 32 }

    func encodedHex(_ code: Int) -> String {
        let width = simple ? 1 : CIDEncoding.width(code)
        return String(format: "%0*X", Int32(width * 2), UInt32(CIDEncoding.raw(code)))
    }
}
