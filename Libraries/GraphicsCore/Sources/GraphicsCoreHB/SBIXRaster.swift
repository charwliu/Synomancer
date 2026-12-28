import CHarfBuzz
import Foundation
import GraphicsCore

/// HarfBuzz supplies PNG strikes. Read the remaining sbix raster formats
/// from the selected face's table, including faces in font collections.
struct SBIXRaster {
    let mime: String
    let x, y, ppem: Int
    private let payload: Range<Int>

    private static func withTable<T>(_ font: OpaquePointer, _ glyph: UInt32, ppem: Int,
                                     _ body: (SBIXRaster, UnsafeRawBufferPointer) throws -> T) rethrows -> T? {
        let face = hb_font_get_face(font)
        let table = hb_face_reference_table(face, 0x73626978)
        defer { hb_blob_destroy(table) }
        var length: UInt32 = 0
        guard let address = hb_blob_get_data(table, &length) else { return nil }
        let data = UnsafeRawBufferPointer(start: address, count: Int(length))
        guard let strike = SBIXRaster(data, count: Int(hb_face_get_glyph_count(face)), glyph: Int(glyph), ppem: ppem)
        else { return nil }
        return try body(strike, data)
    }

    static func contains(_ font: OpaquePointer, glyph: UInt32) -> Bool {
        withTable(font, glyph, ppem: Int.max) { _, _ in true } ?? false
    }

    static func image(_ font: OpaquePointer, glyph: UInt32, ppem: Int) throws -> GlyphImage? {
        try withTable(font, glyph, ppem: ppem) { strike, data in
            let bytes = Data(UnsafeRawBufferPointer(rebasing: data[strike.payload]))
            guard let info = RasterDecoder.decode(bytes, mimeType: strike.mime), info.frameCount == 1,
                  info.size.width * info.size.height <= Double(16 << 20),
                  let pixels = RasterDecoder.decode(bytes, mimeType: strike.mime,
                      maxSize: Int(max(info.size.width, info.size.height)))?.pixels,
                  pixels.bytesPerRow == pixels.width * 4 else { throw FontError.invalidResource }
            let unit = 1 / Double(strike.ppem)
            let origin = Point2D(x: Double(strike.x) * unit, y: -Double(strike.y + pixels.height) * unit)
            let size = Size2D(width: Double(pixels.width) * unit, height: Double(pixels.height) * unit)
            return try GlyphImage(format: .premultipliedSRGBA8, width: pixels.width, height: pixels.height,
                                  bytes: Array(pixels.bytes), emBounds: Rect2D(origin: origin, size: size))
        }
    }

    private init?(_ data: UnsafeRawBufferPointer, count: Int, glyph: Int, ppem requested: Int) {
        func u16(_ i: Int) -> Int { Int(data[i]) * 256 + Int(data[i + 1]) }
        func u32(_ i: Int) -> Int { u16(i) * 65536 + u16(i + 2) }
        guard data.count >= 8, u16(0) == 1, glyph < count else { return nil }
        let strikes = u32(4), header = 8 + 4 * strikes
        guard (1...256).contains(strikes), header <= data.count else { return nil }
        // Match HarfBuzz's smallest adequate ppem, or largest available.
        var start = 0, end = 0, size = 0
        for index in 0..<strikes {
            let offset = u32(8 + 4 * index)
            let limit = index + 1 == strikes ? data.count : u32(12 + 4 * index)
            guard offset >= header, limit <= data.count, limit - offset >= 4 + 4 * (count + 1) else { return nil }
            let candidate = u16(offset)
            if size < requested ? candidate > size : candidate >= requested && candidate < size {
                start = offset
                end = limit
                size = candidate
            }
        }
        guard size > 0 else { return nil }
        var id = glyph
        for _ in 0..<16 {
            guard id < count else { return nil }
            let offset = start + 4 + 4 * id
            let record = start + u32(offset), limit = start + u32(offset + 4)
            guard record >= start + 4 + 4 * (count + 1), limit <= end, limit - record > 8,
                  limit - record - 8 <= 32 << 20 else { return nil }
            switch u32(record + 4) {
            case 0x64757065: // dupe
                guard limit - record == 10 else { return nil }
                id = u16(record + 8)
                continue
            case 0x6a706720: mime = "image/jpeg"
            case 0x74696666: mime = "image/tiff"
            default: return nil
            }
            x = Int(Int16(truncatingIfNeeded: u16(record)))
            y = Int(Int16(truncatingIfNeeded: u16(record + 2)))
            ppem = size
            payload = (record + 8)..<limit
            return
        }
        return nil
    }
}
