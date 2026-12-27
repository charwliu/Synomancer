import Foundation

/// CID-keyed CFF1 subsets store sparse CIDs in glyph order, not a CIDToGIDMap.
/// Expose the unchanged charstrings to HarfBuzz as an outline-only SFNT.
struct CIDFont {
    let data: Data
    var offset = 0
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
    mutating func unpack() throws -> (Data, [UInt16: UInt16]) {
        guard try read() == 1 else { throw PDFUnsupported("CFF version") }
        offset = 2
        offset = try read()
        _ = try singleIndex()
        let top = try singleIndex()
        offset = top.lowerBound
        var charset = 0
        var strings = 0
        var value = 0
        var cid = false
        while offset < top.upperBound {
            let b = try read()
            switch b {
            case 32...246: value = b - 139
            case 247...250: value = try (b - 247) * 256 + read() + 108
            case 251...254: value = try -(b - 251) * 256 - read() - 108
            case 28: value = try read(2)
            case 29: value = try read(4)
            case 30:
                while true {
                    let n = try read()
                    if n & 15 == 15 || n >> 4 == 15 { break }
                }
                value = 0
            case 12:
                let op = try read()
                if op == 30 { cid = true }
                if op == 7 { throw PDFUnsupported("custom CFF FontMatrix") }
            case 15: charset = value
            case 17: strings = value
            default: value = 0
            }
        }
        guard cid, charset > 2, strings > 0 else { throw PDFUnsupported("CFF charset") }
        offset = strings
        let count = try read(2)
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
        return (out, map)
    }
}
