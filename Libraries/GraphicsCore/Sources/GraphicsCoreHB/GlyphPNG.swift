import Foundation
import GraphicsCore
import zlib

/// Decode OpenType PNG strikes without a platform image context.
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
        var depth = 0, interlaced = false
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
                      bytes[start + 10] == 0, bytes[start + 11] == 0, bytes[start + 12] <= 1
                else { throw FontError.unsupported }
                depth = Int(bytes[start + 8])
                interlaced = bytes[start + 12] == 1
                color = Int(bytes[start + 9])
                guard depth == 8 || (depth == 16 && color != 3)
                    || ([1, 2, 4].contains(depth) && (color == 0 || color == 3)) else { throw invalid }
                switch color {
                case 0, 3: channels = 1
                case 2: channels = 3
                case 4: channels = 2
                case 6: channels = 4
                default: throw FontError.unsupported
                }
            case 0x504c5445: // PLTE
                guard size > 0, size <= 768, size % 3 == 0, palette.isEmpty, compressed.isEmpty,
                      color != 0, color != 4, color != 3 || size / 3 <= 1 << depth else { throw invalid }
                palette = Array(bytes[start..<end])
            case 0x74524e53: // tRNS
                guard size > 0, alpha.isEmpty, compressed.isEmpty,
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
        let bits = channels * depth
        let filterStep = (bits + 7) / 8
        // Adam7 resets the previous row and byte packing at every pass.
        // Empty passes have no filter byte, even for a one-pixel glyph.
        let layout = interlaced ? [(0,0,8,8), (4,0,8,8), (0,4,4,8), (2,0,4,4),
                                    (0,2,2,4), (1,0,2,2), (0,1,1,2)] : [(0,0,1,1)]
        var passes = [(x: Int, y: Int, dx: Int, dy: Int, count: Int, stride: Int)]()
        var total = 0
        for (x, y, dx, dy) in layout where x < width && y < height {
            let count = (width - x + dx - 1) / dx
            let stride = (count * bits + 7) / 8 + 1
            passes.append((x, y, dx, dy, count, stride))
            total += stride * ((height - y + dy - 1) / dy)
        }
        var rows = [UInt8](repeating: 0, count: total)
        var length = uLong(rows.count)
        let status = uncompress(&rows, &length, compressed, uLong(compressed.count))
        guard status == Z_OK, length == rows.count else { throw invalid }
        var result = [UInt8](repeating: 0, count: width * height * 4)
        let maximum = (1 << depth) - 1
        let transparent = color == 3 ? [] : Swift.stride(from: 0, to: alpha.count, by: 2).map {
            Int(alpha[$0]) * 256 + Int(alpha[$0 + 1])
        }
        guard transparent.allSatisfy({ $0 <= maximum }) else { throw invalid }
        var row = 0
        for pass in passes {
            let stride = pass.stride
            for y in Swift.stride(from: pass.y, to: height, by: pass.dy) {
                try Task.checkCancellation()
                let filter = rows[row]
                for x in 1..<stride {
                    let i = row + x
                    let a = x > filterStep ? Int(rows[i - filterStep]) : 0
                    let b = y > pass.y ? Int(rows[i - stride]) : 0
                    let c = x > filterStep && y > pass.y ? Int(rows[i - stride - filterStep]) : 0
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
                for x in 0..<pass.count {
                    let i = row + 1 + x * bits / 8
                    func sample(_ channel: Int) -> Int {
                        if depth == 8 { return Int(rows[i + channel]) }
                        if depth == 16 {
                            let offset = i + channel * 2
                            return Int(rows[offset]) * 256 + Int(rows[offset + 1])
                        }
                        let shift = 8 - depth - (x * depth % 8)
                        return (Int(rows[i]) >> shift) & maximum
                    }
                    func byte(_ value: Int) -> UInt8 {
                        UInt8((value * 255 + maximum / 2) / maximum)
                    }
                    let r, g, b, a: UInt8
                    switch color {
                    case 3:
                        let index = sample(0), p = index * 3
                        guard p + 2 < palette.count else { throw invalid }
                        (r, g, b) = (palette[p], palette[p + 1], palette[p + 2])
                        a = index < alpha.count ? alpha[index] : 255
                    case 0, 4:
                        let gray = sample(0)
                        r = byte(gray)
                        g = r
                        b = r
                        a = color == 4 ? byte(sample(1)) : (transparent.first == gray ? 0 : 255)
                    default:
                        let red = sample(0), green = sample(1), blue = sample(2)
                        (r, g, b) = (byte(red), byte(green), byte(blue))
                        if color == 6 {
                            a = byte(sample(3))
                        } else {
                            // Compare the original samples before rounding 16-bit channels.
                            a = transparent.count == 3 && transparent[0] == red
                                && transparent[1] == green && transparent[2] == blue ? 0 : 255
                        }
                    }
                    let dest = (y * width + pass.x + x * pass.dx) * 4
                    func premultiply(_ value: UInt8) -> UInt8 { UInt8((Int(value) * Int(a) + 127) / 255) }
                    result[dest] = premultiply(r)
                    result[dest + 1] = premultiply(g)
                    result[dest + 2] = premultiply(b)
                    result[dest + 3] = a
                }
                row += stride
            }
        }
        return (width, height, result)
    }
}
