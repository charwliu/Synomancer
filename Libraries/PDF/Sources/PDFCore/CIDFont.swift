import CoreGraphics
import Foundation

/// CID-keyed CFF1 subsets store sparse CIDs in glyph order, not a CIDToGIDMap.
/// Expose the unchanged charstrings to HarfBuzz as an outline-only SFNT.
struct CIDFont {
    let data: Data
    var offset = 0
    private(set) var encoding = 0
    private(set) var outlineTransform = CGAffineTransform.identity
    private var charset = 0
    private var glyphCount = 0
    mutating func read(_ length: Int = 1) throws -> Int {
        guard offset >= 0, offset <= data.count - length, (1...4).contains(length) else {
            throw PDFUnsupported("CFF offset")
        }
        defer { offset += length }
        var result = 0
        for i in offset..<(offset + length) { result = (result << 8) | Int(data[i]) }
        return result
    }
    mutating func singleIndex() throws -> Range<Int> {
        guard try read(2) == 1 else { throw PDFUnsupported("CFF INDEX") }
        let size = try read()
        guard try read(size) == 1 else { throw PDFUnsupported("CFF first offset") }
        let length = try read(size) - 1
        guard length > 0, length <= data.count - offset else { throw PDFUnsupported("CFF length") }
        defer { offset += length }
        return offset..<(offset + length)
    }
    /// Preserve the original OpenType metrics and cmap. Parse the CFF charset
    /// separately since a PDF CID is not necessarily a glyph index.
    static func openTypeTable(_ bytes: Data) throws -> Data {
        var file = CIDFont(data: bytes)
        guard try file.read(4) == 0x4f54_544f else { throw PDFUnsupported("OpenType CFF signature") }
        let count = try file.read(2)
        let start = 12 + count * 16
        guard (1...4096).contains(count), start <= bytes.count else { throw PDFUnsupported("OpenType table count") }
        var table: Range<Int>?
        var version = 0
        var glyphs: Int?
        for i in 0..<count {
            file.offset = 12 + i * 16
            let tag = try file.read(4)
            guard tag == 0x4346_4620 || tag == 0x4346_4632 || tag == 0x6d61_7870 else { continue }
            file.offset += 4
            let offset = try file.read(4)
            let length = try file.read(4)
            guard offset >= start, length > 0, offset <= bytes.count - length else {
                throw PDFUnsupported("OpenType CFF table")
            }
            if tag == 0x6d61_7870 { // maxp
                guard length >= 6, glyphs == nil else { throw PDFUnsupported("OpenType maxp") }
                file.offset = offset + 4
                glyphs = try file.read(2)
                continue
            }
            version = tag == 0x4346_4620 ? 1 : 2
            guard table == nil, bytes[offset] == version else { throw PDFUnsupported("ambiguous CFF version") }
            table = offset..<(offset + length)
        }
        let result = bytes.subdata(in: try require(table, "missing CFF table"))
        if version == 2 {
            var cff = CIDFont(data: result)
            try cff.validateCFF2(glyphs: require(glyphs, "CFF2 maxp"))
        }
        return result
    }

    // CFF2 has no charset or Encoding. Its Top DICT follows the header
    // directly and the CharStrings INDEX uses a 32-bit count. Empty glyphs
    // may have equal adjacent offsets. HarfBuzz interprets variation data.
    private mutating func validateCFF2(glyphs: Int) throws {
        offset = 1
        guard try read() == 0, try read() == 5 else { throw PDFUnsupported("CFF2 header") }
        let length = try read(2)
        guard length > 0, length <= data.count - offset else { throw PDFUnsupported("CFF2 Top DICT") }
        let top = offset..<(offset + length)
        let (_, strings) = try topDictionary(top, wrapped: true)
        guard strings >= top.upperBound + 4, glyphs > 0 else { throw PDFUnsupported("CFF2 CharStrings") }
        offset = strings
        guard try read(4) == glyphs else { throw PDFUnsupported("CFF2 glyph count") }
        let size = try read()
        guard (1...4).contains(size), try read(size) == 1 else { throw PDFUnsupported("CFF2 first offset") }
        let available = data.count - offset - glyphs * size
        var previous = 1
        for _ in 0..<glyphs {
            let next = try read(size)
            guard next >= previous, next - 1 <= available else { throw PDFUnsupported("CFF2 glyph offsets") }
            previous = next
        }
    }

    // CFF DICT real operands are packed decimal nibbles, high digit first.
    private mutating func real(until end: Int) throws -> Double {
        var token = ""
        while offset < end {
            let pair = try read()
            for digit in [pair >> 4, pair & 15] {
                switch digit {
                case 0...9: token += String(digit)
                case 10: token += "."
                case 11: token += "e"
                case 12: token += "e-"
                case 14: token += "-"
                case 15:
                    guard let number = Double(token), number.isFinite else { throw PDFUnsupported("CFF real") }
                    return number
                default: throw PDFUnsupported("reserved CFF digit")
                }
                guard token.utf8.count <= 64 else { throw PDFUnsupported("CFF real length") }
            }
        }
        throw PDFUnsupported("unterminated CFF real")
    }

    private mutating func topDictionary(_ top: Range<Int>, wrapped: Bool) throws -> (Bool, Int) {
        charset = 0
        encoding = 0
        var strings = 0
        var operands = [Double]()
        var cid = false
        var hasMatrix = false
        while offset < top.upperBound {
            let b = try read()
            switch b {
            case 32...246: operands.append(Double(b - 139))
            case 247...250: operands.append(Double(try (b - 247) * 256 + read() + 108))
            case 251...254: operands.append(Double(try -(b - 251) * 256 - read() - 108))
            case 28: operands.append(Double(Int16(truncatingIfNeeded: try read(2))))
            case 29: operands.append(Double(Int32(truncatingIfNeeded: try read(4))))
            case 30: operands.append(try real(until: top.upperBound))
            default:
                defer { operands.removeAll(keepingCapacity: true) }
                if b == 12 {
                    let op = try read()
                    if op == 30 { cid = true }
                    if op == 7 && !wrapped {
                        guard !hasMatrix, operands.count == 6, operands.allSatisfy({ abs($0) <= 1000 }) else {
                            throw PDFUnsupported("CFF FontMatrix")
                        }
                        // The synthetic SFNT has 1000 units per em. HB returns
                        // normalized y-down outlines. Translation is already in em.
                        let m = try matrix(operands)
                        outlineTransform = CGAffineTransform(a: 1000 * m.a, b: -1000 * m.b,
                            c: -1000 * m.c, d: 1000 * m.d, tx: m.tx, ty: -m.ty)
                        hasMatrix = true
                    }
                } else if (15...17).contains(b) {
                    guard operands.count == 1, let value = Int(exactly: operands[0]), value >= 0 else {
                        throw PDFUnsupported("CFF DICT offset")
                    }
                    if b == 15 { charset = value }
                    if b == 16 { encoding = value }
                    if b == 17 { strings = value }
                }
            }
            guard operands.count <= 513 else { throw PDFUnsupported("CFF DICT operands") }
        }
        guard strings > 0, offset == top.upperBound else { throw PDFUnsupported("CFF Top DICT") }
        return (cid, strings)
    }

    mutating func unpack(simple: Bool = false, container: Data? = nil) throws -> (Data, [UInt16: UInt16]?) {
        guard try read() == 1 else { throw PDFUnsupported("CFF version") }
        offset = 2
        offset = try read()
        _ = try singleIndex()
        let top = try singleIndex()
        offset = top.lowerBound
        let (cid, strings) = try topDictionary(top, wrapped: container != nil)
        guard cid != simple else { throw PDFUnsupported("CFF font type") }
        offset = strings
        let count = try read(2)
        guard count > 0 else { throw PDFUnsupported("empty CFF CharStrings") }
        let size = try read()
        guard (1...4).contains(size), offset + (count + 1) * size <= data.count,
              try read(size) == 1 else { throw PDFUnsupported("CFF CharStrings offsets") }
        offset += (count - 1) * size
        let end = try read(size)
        guard end > 1, end - 1 <= data.count - offset else { throw PDFUnsupported("CFF CharStrings length") }
        glyphCount = count
        let map = simple ? nil : try charsetMap()
        if let container { return (container, map) }
        return (wrap(count), map)
    }

    // The same charset structure stores SIDs for a name-keyed font and CIDs
    // for a CID-keyed font. Supplemental encoding records reference SIDs.
    private mutating func charsetMap() throws -> [UInt16: UInt16] {
        let count = glyphCount
        guard charset > 2 else { throw PDFUnsupported("CFF charset") }
        offset = charset
        let format = try read()
        guard format <= 2, count > 0 else { throw PDFUnsupported("CFF range") }
        var map: [UInt16: UInt16] = [0: 0]
        map.reserveCapacity(count)
        while map.count < count {
            let first = try read(2)
            let left = format == 0 ? 0 : try read(format)
            guard first + left <= 65535, map.count + left < count else { throw PDFUnsupported("CFF range length") }
            for code in first...(first + left) {
                guard map[UInt16(code)] == nil else { throw PDFUnsupported("duplicate CID") }
                map[UInt16(code)] = UInt16(map.count)
            }
        }
        return map
    }

    mutating func customEncoding() throws -> [Int: UInt32] {
        guard encoding > 1, glyphCount > 0 else { throw PDFUnsupported("CFF predefined encoding") }
        offset = encoding
        let header = try read()
        let format = header & 127
        guard format <= 1 else { throw PDFUnsupported("CFF encoding format") }
        var result = [Int: UInt32]()
        var glyph = 1
        for _ in 0..<(try read()) {
            let first = try read()
            let last = format == 0 ? first : try first + read()
            guard last <= 255, glyph + last - first < glyphCount else { throw PDFUnsupported("CFF encoding range") }
            for code in first...last {
                guard result[code] == nil else { throw PDFUnsupported("duplicate CFF code") }
                result[code] = UInt32(glyph)
                glyph += 1
            }
        }
        if header & 128 != 0 {
            let cursor = offset
            let ids = charset == 0 ? nil : try charsetMap()
            offset = cursor
            for _ in 0..<(try read()) {
                let code = try read()
                let sid = UInt16(try read(2))
                let gid = try ids.map { try require($0[sid], "CFF supplemental SID") } ?? sid
                guard result[code] == nil, gid > 0, gid < glyphCount else {
                    throw PDFUnsupported("CFF encoding supplement")
                }
                result[code] = UInt32(gid)
            }
        }
        return result
    }

    private func wrap(_ count: Int) -> Data {
        var out = Data(repeating: 0, count: 60)
        func put(_ pos: Int, _ n: Int, _ size: Int = 4) {
            for j in 0..<size { out[pos + j] = UInt8(truncatingIfNeeded: n >> ((size - j - 1) * 8)) }
        }
        put(0, 0x4f54_544f)
        put(4, 3, 2)
        put(6, 32, 2)
        put(8, 1, 2)
        put(10, 16, 2)
        func table(_ index: Int, _ tag: Int, _ bytes: Data) {
            let pos = 12 + 16 * index
            put(pos, tag)
            put(pos + 8, out.count)
            put(pos + 12, bytes.count)
            out.append(bytes)
            while out.count % 4 != 0 { out.append(0) }
        }
        table(0, 0x4346_4620, data)
        let head = out.count
        table(1, 0x6865_6164, Data(repeating: 0, count: 54))
        put(head, 0x10000)
        put(head + 12, 0x5f0f_3cf5)
        put(head + 18, 1000, 2)
        let maxp = out.count
        table(2, 0x6d61_7870, Data(repeating: 0, count: 6))
        put(maxp, 0x5000)
        put(maxp + 4, count, 2)
        return out
    }
}
