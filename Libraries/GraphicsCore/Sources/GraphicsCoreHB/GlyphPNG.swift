import Foundation
import GraphicsCore
import zlib

/// Decode non-interlaced 8-bit OpenType PNG strikes without a platform image context.
enum GlyphPNG {
    static func decode(_ data: Data) throws -> (width: Int, height: Int, pixels: [UInt8]) {
        let invalid = FontError.invalidResource
        guard data.count <= 80 << 20, data.starts(with: [137,80,78,71,13,10,26,10]) else { throw invalid }
        let bytes = [UInt8](data)
        func word(_ offset: Int) -> Int {
            (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16)
                | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
        }
        var cursor = 8, width = 0, height = 0, channels = 0, color = 0
        var palette = [UInt8](), alpha = [UInt8](), compressed = [UInt8]()
        var complete = false
        while cursor <= bytes.count - 12 {
            let size = word(cursor), type = word(cursor + 4), start = cursor + 8
            guard size <= bytes.count - start - 4 else { throw invalid }
            let end = start + size
            let checksum = bytes.withUnsafeBufferPointer {
                crc32(0, $0.baseAddress! + cursor + 4, UInt32(size + 4))
            }
            guard checksum == word(end), cursor != 8 || type == 0x49484452 else { throw invalid }
            cursor = end + 4
            switch type {
            case 0x49484452: // IHDR
                guard size == 13, width == 0 else { throw invalid }
                width = word(start)
                height = word(start + 4)
                guard width > 0, height > 0, width <= 16384, height <= 16384, width <= (16 << 20) / height,
                      bytes[start + 8] == 8, bytes[start + 10...start + 12].allSatisfy({ $0 == 0 })
                else { throw FontError.unsupported }
                color = Int(bytes[start + 9])
                switch color {
                case 0, 3: channels = 1
                case 2: channels = 3
                case 4: channels = 2
                case 6: channels = 4
                default: throw FontError.unsupported
                }
            case 0x504c5445: // PLTE
                guard size > 0, size <= 768, size % 3 == 0, palette.isEmpty else { throw invalid }
                palette = Array(bytes[start..<end])
            case 0x74524e53: // tRNS
                guard size > 0, alpha.isEmpty,
                      (color == 3 && size <= palette.count / 3) || (color == 0 && size == 2)
                        || (color == 2 && size == 6) else { throw invalid }
                alpha = Array(bytes[start..<end])
            case 0x49444154: compressed += bytes[start..<end] // IDAT
            case 0x49454e44: // IEND
                guard size == 0, cursor == bytes.count else { throw invalid }
                complete = true
            default:
                guard type & 0x20000000 != 0 else { throw FontError.unsupported }
            }
        }
        guard complete, !compressed.isEmpty else { throw invalid }
        let stride = width * channels + 1
        var rows = [UInt8](repeating: 0, count: stride * height)
        var length = uLong(rows.count)
        let status = uncompress(&rows, &length, compressed, uLong(compressed.count))
        guard status == Z_OK, length == rows.count else { throw invalid }
        var result = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let row = y * stride
            let filter = rows[row]
            for x in 1..<stride {
                let i = row + x
                let a = x > channels ? Int(rows[i - channels]) : 0
                let b = y > 0 ? Int(rows[i - stride]) : 0
                let c = x > channels && y > 0 ? Int(rows[i - stride - channels]) : 0
                let prediction: Int
                switch filter {
                case 0: prediction = 0
                case 1: prediction = a
                case 2: prediction = b
                case 3: prediction = (a + b) / 2
                case 4:
                    let pa = abs(b - c), pb = abs(a - c), pc = abs(a + b - 2 * c)
                    prediction = pa <= pb && pa <= pc ? a : (pb <= pc ? b : c)
                default: throw invalid
                }
                rows[i] &+= UInt8(prediction)
            }
            for x in 0..<width {
                let i = row + 1 + x * channels, dest = (y * width + x) * 4
                let r, g, b, a: UInt8
                switch color {
                case 3:
                    let index = Int(rows[i]), p = index * 3
                    guard p + 2 < palette.count else { throw invalid }
                    (r, g, b) = (palette[p], palette[p + 1], palette[p + 2])
                    a = index < alpha.count ? alpha[index] : 255
                case 0, 4:
                    (r, g, b) = (rows[i], rows[i], rows[i])
                    a = color == 4 ? rows[i + 1] : (alpha == [0, r] ? 0 : 255)
                default:
                    (r, g, b) = (rows[i], rows[i + 1], rows[i + 2])
                    a = color == 6 ? rows[i + 3] : (alpha == [0, r, 0, g, 0, b] ? 0 : 255)
                }
                func premultiply(_ value: UInt8) -> UInt8 { UInt8((Int(value) * Int(a) + 127) / 255) }
                result[dest] = premultiply(r)
                result[dest + 1] = premultiply(g)
                result[dest + 2] = premultiply(b)
                result[dest + 3] = a
            }
        }
        return (width, height, result)
    }
}
