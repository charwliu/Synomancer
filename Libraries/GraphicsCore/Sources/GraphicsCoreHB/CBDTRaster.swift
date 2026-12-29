import CHarfBuzz
import Foundation
import GraphicsCore

/// Locate bitmaps by glyph, not just by the nearest size. An EBLC or CBLC
/// strike can cover only a subset of glyphs, including holes in its range.
struct EmbeddedStrike {
    private enum Tables {
        case color, grayscale, legacy

        var location: UInt32 {
            switch self {
            case .color: 0x43424C43 // CBLC
            case .grayscale: 0x45424C43 // EBLC
            case .legacy: 0x626C6F63 // bloc
            }
        }

        var data: UInt32 {
            switch self {
            case .color: 0x43424454 // CBDT
            case .grayscale: 0x45424454 // EBDT
            case .legacy: 0x62646174 // bdat
            }
        }

        var version: UInt8 { self == .color ? 3 : 2 }
    }

    private let tables: Tables
    private let record: Range<Int>
    private let xPpem, yPpem, format: Int
    private let depth, strikeIndex: Int
    private let shared: [UInt8]

    private static func table<T>(_ font: OpaquePointer, tag: UInt32, version: UInt8,
                                 _ body: (UnsafeRawBufferPointer) throws -> T?) rethrows -> T? {
        let blob = hb_face_reference_table(hb_font_get_face(font), tag)
        defer { hb_blob_destroy(blob) }
        var count: UInt32 = 0
        guard let bytes = hb_blob_get_data(blob, &count), count >= 4 else { return nil }
        let buffer = UnsafeRawBufferPointer(start: bytes, count: Int(count))
        guard buffer[0] == 0, buffer[1] == version else { return nil }
        return try body(buffer)
    }

    static func find(_ font: OpaquePointer, glyph: UInt32, ppem: Int, monochrome: Bool = false) throws -> EmbeddedStrike? {
        guard glyph <= 65535 else { return nil }
        if !monochrome { return try find(font, glyph: glyph, ppem: ppem, tables: .color) }
        return try find(font, glyph: glyph, ppem: ppem, tables: .grayscale)
            ?? find(font, glyph: glyph, ppem: ppem, tables: .legacy)
    }

    private static func find(_ font: OpaquePointer, glyph: UInt32, ppem: Int, tables: Tables,
                             onlyStrike: Int? = nil) throws -> EmbeddedStrike? {
        guard glyph < hb_face_get_glyph_count(hb_font_get_face(font)) else { return nil }
        return try table(font, tag: tables.location, version: tables.version) { bytes in
            let invalid = FontError.invalidResource
            let gid = Int(glyph)
            func u16(_ i: Int) -> Int { Int(bytes[i]) * 256 + Int(bytes[i + 1]) }
            func u32(_ i: Int) -> Int { u16(i) * 65536 + u16(i + 2) }
            func lowerBound(_ offset: Int, _ count: Int, _ stride: Int, _ field: Int = 0) -> Int {
                var lo = 0, hi = count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if u16(offset + mid * stride + field) < gid { lo = mid + 1 } else { hi = mid }
                }
                return lo
            }
            guard bytes.count >= 8 else { throw invalid }
            let count = u32(4), header = 8 + count * 48
            guard count <= 256, header <= bytes.count else { throw invalid }
            var best: EmbeddedStrike?
            for i in 0..<count where onlyStrike == nil || onlyStrike == i {
                let size = 8 + 48 * i
                guard gid >= u16(size + 40), gid <= u16(size + 42) else { continue }
                let x = Int(bytes[size + 44]), y = Int(bytes[size + 45])
                guard x > 0, y > 0 else { throw invalid }
                if let old = best?.yPpem, old < ppem ? y <= old : y < ppem || y >= old { continue }
                let base = u32(size), limit = base + u32(size + 4), subtableCount = u32(size + 8)
                guard base >= header, limit <= bytes.count, base + 8 * subtableCount <= limit else { throw invalid }
                let index = lowerBound(base, subtableCount, 8, 2)
                guard index < subtableCount else { continue }
                let item = base + 8 * index
                let first = u16(item), last = u16(item + 2)
                guard first <= gid, gid <= last else { continue }
                let sub = base + u32(item + 4), start = sub + 8
                guard sub >= base + 8 * subtableCount, start <= limit else { throw invalid }
                let kind = u16(sub), format = u16(sub + 2), offset = u32(sub + 4)
                let depth = Int(bytes[size + 46])
                if tables != .color {
                    guard [1, 2, 5, 6, 7, 8, 9].contains(format) else { continue }
                    guard [1, 2, 4, 8].contains(depth) else { throw invalid }
                } else if !(17...19).contains(format) { continue }
                var shared = [UInt8]()
                let low, high: Int
                switch kind {
                case 1, 3: // Dense 32- or 16-bit offset array, including sentinel.
                    let step = kind == 1 ? 4 : 2
                    guard start + (last - first + 2) * step <= limit else { throw invalid }
                    let pos = start + (gid - first) * step
                    low = kind == 1 ? u32(pos) : u16(pos)
                    high = kind == 1 ? u32(pos + step) : u16(pos + step)
                case 2, 5: // Constant record size and common big glyph metrics.
                    guard start + 12 <= limit else { throw invalid }
                    let length = u32(start)
                    shared = Array(bytes[(start + 4)..<(start + 12)])
                    var slot = gid - first
                    if kind == 5 {
                        guard start + 16 <= limit else { throw invalid }
                        let n = u32(start + 12), ids = start + 16
                        guard n <= last - first + 1, ids + 2 * n <= limit else { throw invalid }
                        slot = lowerBound(ids, n, 2)
                        guard slot < n, u16(ids + 2 * slot) == gid else { continue }
                    }
                    low = length * slot
                    high = low + length
                case 4: // Sparse glyph/offset pairs plus a terminal offset.
                    guard start + 4 <= limit else { throw invalid }
                    let n = u32(start), ids = start + 4
                    guard n <= last - first + 1, ids + 4 * (n + 1) <= limit else { throw invalid }
                    let slot = lowerBound(ids, n, 4)
                    guard slot < n, u16(ids + 4 * slot) == gid else { continue }
                    low = u16(ids + 4 * slot + 2)
                    high = u16(ids + 4 * slot + 6)
                default: continue
                }
                guard low != high else { continue }
                guard low < high, offset + low >= 4 else { throw invalid }
                best = EmbeddedStrike(tables: tables, record: (offset + low)..<(offset + high), xPpem: x, yPpem: y,
                                  format: format, depth: depth, strikeIndex: i, shared: shared)
            }
            return best
        }
    }

    // EBDT stores coverage, not colour. Components address the same strike
    // and use signed offsets from the parent bitmap's top left.
    private func coverage(_ font: OpaquePointer, _ bytes: UnsafeRawBufferPointer,
                          nesting: Int, budget: inout Int) throws -> GlyphImage {
        try Task.checkCancellation()
        let invalid = FontError.invalidResource
        guard nesting < 16, budget > 0 else { throw FontError.limitExceeded }
        budget -= 1
        let header = format == 5 ? 0 : [1, 2, 8].contains(format) ? 5 : 8
        let start = record.lowerBound + header
        guard record.upperBound <= bytes.count, start <= record.upperBound else { throw invalid }
        let metrics = header == 0 ? shared : Array(bytes[record.lowerBound..<start])
        guard metrics.count >= 5 else { throw invalid }
        let w = Int(metrics[1]), h = Int(metrics[0])
        guard w > 0, h > 0 else { throw invalid }
        var pixels = [UInt8](repeating: 0, count: w * h)
        if format == 8 || format == 9 {
            let countAt = start + (format == 8 ? 1 : 0)
            guard countAt + 2 <= record.upperBound else { throw invalid }
            let count = Int(bytes[countAt]) * 256 + Int(bytes[countAt + 1])
            guard count > 0, count <= budget, countAt + 2 + 4 * count <= record.upperBound else { throw invalid }
            for i in 0..<count {
                let pos = countAt + 2 + 4 * i
                let id = UInt32(bytes[pos]) * 256 + UInt32(bytes[pos + 1])
                let dx = Int(Int8(bitPattern: bytes[pos + 2])), dy = Int(Int8(bitPattern: bytes[pos + 3]))
                guard let child = try Self.find(font, glyph: id, ppem: yPpem, tables: tables,
                                                onlyStrike: strikeIndex) else { throw invalid }
                let mask = try child.coverage(font, bytes, nesting: nesting + 1, budget: &budget)
                for y in 0..<mask.height where (0..<h).contains(y + dy) {
                    for x in 0..<mask.width where (0..<w).contains(x + dx) {
                        let target = (y + dy) * w + x + dx
                        pixels[target] = max(pixels[target], mask.bytes[y * mask.width + x])
                    }
                }
            }
        } else {
            let row = format == 1 || format == 6 ? (w * depth + 7) / 8 * 8 : w * depth
            guard start + (row * h + 7) / 8 <= record.upperBound else { throw invalid }
            let mask = (1 << depth) - 1
            for y in 0..<h {
                for x in 0..<w {
                    let bit = y * row + x * depth
                    let value = Int(bytes[start + bit / 8]) >> (8 - depth - bit % 8)
                    pixels[y * w + x] = UInt8((value & mask) * 255 / mask)
                }
            }
        }
        let origin = Point2D(x: Double(Int8(bitPattern: metrics[2])) / Double(xPpem),
                             y: -Double(Int8(bitPattern: metrics[3])) / Double(yPpem))
        let size = Size2D(width: Double(w) / Double(xPpem), height: Double(h) / Double(yPpem))
        return try GlyphImage(format: .alpha8, width: w, height: h, bytes: pixels,
                              emBounds: Rect2D(origin: origin, size: size))
    }

    func image(_ font: OpaquePointer) throws -> GlyphImage {
        let invalid = FontError.invalidResource
        if tables != .color {
            var budget = 1024
            guard let mask = try Self.table(font, tag: tables.data, version: tables.version, { bytes in
                try coverage(font, bytes, nesting: 0, budget: &budget)
            }) else { throw invalid }
            return mask
        }
        let result: GlyphImage? = try Self.table(font, tag: tables.data, version: tables.version) { bytes in // CBDT
            let header = format == 17 ? 5 : format == 18 ? 8 : 0
            let start = record.lowerBound + header + 4
            guard record.upperBound <= bytes.count, start <= record.upperBound else { throw invalid }
            let metrics = header == 0 ? shared : Array(bytes[record.lowerBound..<(start - 4)])
            let length = bytes[(start - 4)..<start].reduce(0) { $0 * 256 + Int($1) }
            guard metrics.count >= 5, length <= 80 << 20, start + length <= record.upperBound else { throw invalid }
            let png = Data(UnsafeRawBufferPointer(rebasing: bytes[start..<(start + length)]))
            let (w, h, pixels) = try GlyphPNG.decode(png)
            guard w == Int(metrics[1]), h == Int(metrics[0]) else { throw invalid }
            let origin = Point2D(x: Double(Int8(bitPattern: metrics[2])) / Double(xPpem),
                                 y: -Double(Int8(bitPattern: metrics[3])) / Double(yPpem))
            let size = Size2D(width: Double(w) / Double(xPpem), height: Double(h) / Double(yPpem))
            return try GlyphImage(format: .premultipliedSRGBA8, width: w, height: h,
                                  bytes: pixels, emBounds: Rect2D(origin: origin, size: size))
        }
        guard let result else { throw invalid }
        return result
    }
}
