import Foundation
import GraphicsCore
@_spi(PDFText) import GraphicsCoreHB

/// Materialize the default instance for PDF consumers that cannot load
/// CFF2 fonts. Retain the glyph order and all horizontal metrics.
enum StaticCFF {
    private static func word(_ n: Int) -> Data {
        withUnsafeBytes(of: UInt16(truncatingIfNeeded: n).bigEndian) { Data($0) }
    }

    private static func long(_ n: Int) -> Data {
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: n).bigEndian) { Data($0) }
    }

    private static func index(_ items: [Data]) -> Data {
        var result = word(items.count)
        if items.isEmpty { return result }
        result.append(4)
        var offset = 1
        result += long(offset)
        for bytes in items {
            offset += bytes.count
            result += long(offset)
        }
        for bytes in items { result += bytes }
        return result
    }

    // Type 2 charstrings use relative coordinates. Quantize absolute points
    // before differencing so rounding never accumulates across contours.
    private static func charString(_ outline: [PathElement2D], advance: Int, units: Int) -> Data? {
        var bytes = Data([28]) + word(advance)
        var x = 0, y = 0
        func delta(_ value: Int) -> Bool {
            guard Int32(exactly: value) != nil else { return false }
            if value % 65536 == 0 {
                bytes.append(28)
                bytes += word(value / 65536)
            } else {
                bytes.append(255)
                bytes += long(value)
            }
            return true
        }
        func point(_ p: Point2D) -> Bool {
            let scale = Double(units) * 65536
            guard let a = Int32(exactly: (p.x * scale).rounded()),
                  let b = Int32(exactly: (-p.y * scale).rounded()),
                  delta(Int(a) - x), delta(Int(b) - y) else { return false }
            x = Int(a)
            y = Int(b)
            return true
        }
        for element in outline {
            switch element {
            case .move(let p):
                guard point(p) else { return nil }
                bytes.append(21)
            case .line(let p):
                guard point(p) else { return nil }
                bytes.append(5)
            case .cubic(let a, let b, let p):
                guard point(a), point(b), point(p) else { return nil }
                bytes.append(8)
            case .close: break
            case .quad: return nil
            }
            guard bytes.count < 65535 else { return nil }
        }
        bytes.append(14)
        return bytes
    }

    private static func cff(_ programs: [Data], name: String, bounds: Data, labels: [String]?) -> Data {
        let header = Data([1, 0, 4, 4]) + index([Data(name.utf8)])
        let names = labels ?? (1..<programs.count).map { "gid\($0)" }
        let strings = index(names.map { Data($0.utf8) }) + word(0)
        var charset = Data([0])
        for id in 1..<programs.count { charset += word(390 + id) }
        let chars = index(programs)
        func top(_ start: Int) -> Data {
            var dict = Data()
            for i in stride(from: 0, to: 8, by: 2) {
                dict.append(28)
                dict += bounds[i..<(i + 2)]
            }
            dict.append(5)
            dict.append(29)
            dict += long(start)
            dict += [15, 29]
            dict += long(start + charset.count)
            dict += [17, 139, 29]
            dict += long(start + charset.count + chars.count)
            dict.append(18)
            return index([dict])
        }
        let start = header.count + top(0).count + strings.count
        return header + top(start) + strings + charset + chars
    }

    private static func sfnt(_ tables: [String: Data]) -> Data {
        func checksum(_ bytes: Data) -> Int {
            var sum: UInt32 = 0
            bytes.withUnsafeBytes { raw in
                for i in stride(from: 0, to: raw.count, by: 4) {
                    sum &+= UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: i, as: UInt32.self))
                }
            }
            return Int(sum)
        }
        let count = tables.count
        let power = Int.bitWidth - count.leadingZeroBitCount - 1
        let range = 16 << power
        var directory = Data("OTTO".utf8) + word(count) + word(range) + word(power) + word(count * 16 - range)
        var body = Data(), adjustment = 0
        for (tag, var bytes) in tables.sorted(by: { $0.key < $1.key }) {
            let start = 12 + count * 16 + body.count
            if tag == "head" {
                adjustment = start + 8
                bytes.replaceSubrange(8..<12, with: long(0))
            }
            let length = bytes.count
            while bytes.count % 4 != 0 { bytes.append(0) }
            directory += Data(tag.utf8) + long(checksum(bytes)) + long(start) + long(length)
            body += bytes
        }
        var result = directory + body
        result.replaceSubrange(adjustment..<(adjustment + 4), with: long(0xb1b0afba - checksum(result)))
        return result
    }

    static func instance(_ data: Data, name: String, count: Int, fonts: HBFonts, face: FontID,
                         labels: [String]? = nil) throws -> Data? {
        guard data.count >= 12, data.count <= 16 << 20, (2...8192).contains(count),
              labels == nil || labels?.count == count - 1, (1...63).contains(name.utf8.count),
              name.utf8.allSatisfy({ (33...126).contains($0) && !"[](){}<>/%".utf8.contains($0) }) else { return nil }
        var file = CIDFont(data: data)
        file.offset = 4
        let n = try file.read(2)
        guard 12 + 16 * n <= data.count else { return nil }
        let required = ["OS/2", "cmap", "head", "hhea", "hmtx", "maxp", "name", "post"]
        var tables = [String: Data](), remaining = data.count
        for i in 0..<n {
            let start = 12 + 16 * i
            let tag = String(decoding: data[start..<(start + 4)], as: UTF8.self)
            guard tag != "DSIG" else { return nil }
            if !required.contains(tag) { continue }
            file.offset = start + 8
            let offset = try file.read(4), length = try file.read(4)
            guard tables[tag] == nil, offset >= 12 + 16 * n, length <= data.count - offset,
                  length <= remaining else { return nil }
            remaining -= length
            tables[tag] = data.subdata(in: offset..<(offset + length))
        }
        guard tables.count == required.count, let head = tables["head"], head.count >= 54,
              let hhea = tables["hhea"], hhea.count >= 36, let hmtx = tables["hmtx"],
              let os = tables["OS/2"], os.count >= 10, os[8] == 0, [0, 4, 8].contains(os[9]),
              let post = tables["post"], post.count >= 32 else { return nil }
        let units = Int(head[18]) * 256 + Int(head[19])
        let metrics = Int(hhea[34]) * 256 + Int(hhea[35])
        guard units == 1000, (1...count).contains(metrics), hmtx.count >= (count + metrics) * 2 else { return nil }
        var programs = [Data](), size = 0
        for id in 0..<count {
            try Task.checkCancellation()
            let offset = min(id, metrics - 1) * 4
            let advance = Int(hmtx[offset]) * 256 + Int(hmtx[offset + 1])
            guard advance <= 32767, let outline = try fonts.outline(GlyphID(UInt32(id)), in: face),
                  let bytes = charString(outline, advance: advance, units: units) else { return nil }
            size += bytes.count
            guard size <= 8 << 20 else { return nil }
            programs.append(bytes)
        }
        tables["post"] = long(0x30000) + post[4..<32]
        tables["CFF "] = cff(programs, name: name, bounds: head.subdata(in: 36..<44), labels: labels)
        let result = sfnt(tables)
        guard result.count <= 16 << 20 else { return nil }
        let check = try HBFonts(files: [], embedded: [result])
        guard let instance = check.fonts.first else { return nil }
        if let labels {
            for (index, label) in labels.enumerated() {
                guard try check.embeddedGlyph(instance, name: label).value == index + 1 else { return nil }
            }
        }
        for id in 0..<count {
            try Task.checkCancellation()
            let glyph = GlyphID(UInt32(id))
            guard try check.outline(glyph, in: instance) == fonts.outline(glyph, in: face) else { return nil }
        }
        return result
    }
}
