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

    // Some extractors discard leading zero bytes in ToUnicode keys.
    // Test the other possible widths without scanning the entire map.
    static func ambiguous(_ code: Int, in values: [Int: String]) -> Bool {
        let value = raw(code)
        for width in 1...4 where value < (1 << (8 * width)) {
            let other = tags[width] + value
            if other != code, let text = values[other], text != values[code] { return true }
        }
        return false
    }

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
        guard !spaces.isEmpty else { throw PDFUnsupported("empty encoding CMap") }
    }

    private static func prefix(_ range: ClosedRange<Int>) -> ClosedRange<Int> {
        let shift = 8 * (4 - width(range.lowerBound))
        return (raw(range.lowerBound) << shift)...(((raw(range.upperBound) + 1) << shift) - 1)
    }

    // In GBK2K and custom multibyte encodings, byte ranges can be
    // rectangular. For example, 9140..93FE excludes 9231, which may
    // begin a longer code. Partition only colliding numeric intervals.
    private static func disambiguate(_ ranges: [ClosedRange<Int>]) throws -> [ClosedRange<Int>] {
        guard let first = ranges.first, ranges.contains(where: { width($0.lowerBound) != width(first.lowerBound) })
        else { return ranges }
        var result = ranges
        // Each subdivision fixes one more leading byte of a 2–4 byte code.
        for _ in 1...3 {
            try Task.checkCancellation()
            let projected = result.map(prefix)
            let order = result.indices.sorted { projected[$0].lowerBound < projected[$1].lowerBound }
            var split = Set<Int>()
            var farthest = order[0]
            for index in order.dropFirst() {
                if projected[farthest].overlaps(projected[index]) {
                    split.insert(farthest)
                    split.insert(index)
                }
                if projected[index].upperBound > projected[farthest].upperBound { farthest = index }
            }
            if split.isEmpty { break }
            var next = [ClosedRange<Int>]()
            for (index, range) in result.enumerated() {
                let low = range.lowerBound, high = range.upperBound
                let diff = low ^ high
                guard split.contains(index), diff >= 256 else { next.append(range); continue }
                let shift = ((Int.bitWidth - diff.leadingZeroBitCount - 1) / 8) * 8
                let step = 1 << shift
                let start = low % step, end = high % step
                guard start <= end, start != 0 || end != step - 1 else { next.append(range); continue }
                let count = high / step - low / step + 1
                guard next.count + count + result.count - index - 1 <= 262_144 else {
                    throw PDFUnsupported("CMap codespace limit")
                }
                for base in stride(from: low - start, through: high - end, by: step) {
                    next.append((base + start)...(base + end))
                }
            }
            guard next.count > result.count else { break }
            result = next
        }
        return result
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
        let prefixes = merged.map(Self.prefix).sorted { $0.lowerBound < $1.lowerBound }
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
            try mergeSpaces(Self.disambiguate(localRanges))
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
        if left < notDef.count, notDef[left].range.contains(code) { return notDef[left].cid }
        // A valid code without an explicit mapping uses the descendant's
        // CID 0. A partial prefix must still be allowed to consume more bytes.
        return contains(code) ? 0 : nil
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
        throw PDFUnsupported("truncated or out-of-space CMap code")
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
        // Type 3 widths are in glyph space. Only their horizontal projection
        // advances a simple font, even for a rotated or reflected FontMatrix.
        if let type3 { return (widths[code] ?? 0) * (type3.transform.a * 1000) }
        return widths[cidEncoding?.cid(code) ?? code] ?? defaultWidth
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
