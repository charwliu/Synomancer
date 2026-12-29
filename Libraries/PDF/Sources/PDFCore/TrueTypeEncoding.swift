import Foundation

/// PDF simple fonts use byte codes in the Windows symbol (3,0) or Macintosh
/// Roman (1,0) cmap, even when a Unicode subtable exists in the same face.
/// Keep the original font intact for HarfBuzz outline lookup by glyph ID.
struct TrueTypeEncoding {
    let symbol: Bool
    private let table: Data
    private let format: Int

    init?(_ bytes: Data) throws {
        func read(_ offset: Int, _ size: Int, end: Int) throws -> Int {
            guard offset >= 0, offset <= end - size else { throw PDFUnsupported("TrueType cmap offset") }
            return bytes[offset..<(offset + size)].reduce(0) { $0 * 256 + Int($1) }
        }
        let count = try read(4, 2, end: bytes.count)
        let directory = 12 + 16 * count
        guard count <= 4096, directory <= bytes.count else { throw PDFUnsupported("TrueType directory") }
        var cmap: Range<Int>?
        for i in stride(from: 12, to: directory, by: 16) where try read(i, 4, end: directory) == 0x636D6170 {
            let start = try read(i + 8, 4, end: directory)
            let size = try read(i + 12, 4, end: directory)
            guard cmap == nil, start >= directory, size >= 4, start <= bytes.count - size else {
                throw PDFUnsupported("TrueType cmap table")
            }
            cmap = start..<(start + size)
        }
        guard let cmap else { return nil }
        let base = cmap.lowerBound, end = cmap.upperBound
        let records = try read(base + 2, 2, end: end)
        let first = base + 4 + records * 8
        guard try read(base, 2, end: end) == 0, records <= 4096, first <= end else {
            throw PDFUnsupported("TrueType cmap records")
        }
        var selected: (symbol: Bool, start: Int)?
        for i in stride(from: base + 4, to: first, by: 8) {
            let platform = try read(i, 4, end: end)
            guard platform == 0x30000 || platform == 0x10000 else { continue }
            selected = (platform == 0x30000, base + (try read(i + 4, 4, end: end)))
            if platform == 0x30000 { break }
        }
        guard let selected else { return nil }
        symbol = selected.symbol
        let start = selected.start
        guard start >= first else { throw PDFUnsupported("TrueType cmap header") }
        format = try read(start, 2, end: end)
        let wide = format == 12 || format == 13
        let length = try read(start + (wide ? 4 : 2), wide ? 4 : 2, end: end)
        guard length >= 6, start <= end - length else { throw PDFUnsupported("TrueType cmap length") }
        let limit = start + length
        switch format {
        case 0:
            guard length >= 262 else { throw PDFUnsupported("TrueType byte cmap") }
        case 4:
            let twice = try read(start + 6, 2, end: limit)
            guard twice > 0, twice.isMultiple(of: 2), 16 + 4 * twice <= length else {
                throw PDFUnsupported("TrueType cmap segments")
            }
        case 6:
            guard try 10 + 2 * read(start + 8, 2, end: limit) <= length else {
                throw PDFUnsupported("TrueType trimmed cmap")
            }
        case 12, 13:
            guard try 16 + 12 * read(start + 12, 4, end: limit) <= length else {
                throw PDFUnsupported("TrueType cmap groups")
            }
        default: throw PDFUnsupported("TrueType byte encoding format")
        }
        table = bytes.subdata(in: start..<limit)
    }

    func glyph(_ code: Int) throws -> UInt32? {
        func word(_ i: Int) -> Int { Int(table[i]) * 256 + Int(table[i + 1]) }
        func long(_ i: Int) -> Int { word(i) * 65536 + word(i + 2) }
        let gid: Int
        switch format {
        case 0:
            guard code < 256 else { return nil }
            gid = Int(table[6 + code])
        case 6:
            let index = code - word(6)
            guard index >= 0, index < word(8) else { return nil }
            gid = word(10 + index * 2)
        case 4:
            let size = word(6)
            var low = 0, high = size / 2
            while low < high {
                let mid = (low + high) / 2
                if word(14 + mid * 2) < code { low = mid + 1 } else { high = mid }
            }
            guard low < size / 2 else { return nil }
            let segment = 16 + size + low * 2
            let start = word(segment)
            guard code >= start else { return nil }
            let delta = word(segment + size)
            let offset = segment + size * 2
            let distance = word(offset)
            if distance == 0 {
                gid = (code + delta) & 65535
            } else {
                let location = offset + distance + (code - start) * 2
                guard distance.isMultiple(of: 2), location >= 16 + size * 4, location <= table.count - 2 else {
                    throw PDFUnsupported("TrueType cmap glyph offset")
                }
                let raw = word(location)
                gid = raw == 0 ? 0 : (raw + delta) & 65535
            }
        case 12, 13:
            let count = long(12)
            var low = 0, high = count
            while low < high {
                let mid = (low + high) / 2
                if long(20 + mid * 12) < code { low = mid + 1 } else { high = mid }
            }
            guard low < count else { return nil }
            let group = 16 + low * 12
            let start = long(group)
            guard code >= start else { return nil }
            gid = long(group + 8) + (format == 12 ? code - start : 0)
        default: return nil
        }
        guard gid <= 65535 else { throw PDFUnsupported("TrueType cmap glyph ID") }
        return gid == 0 ? nil : UInt32(gid)
    }
}
