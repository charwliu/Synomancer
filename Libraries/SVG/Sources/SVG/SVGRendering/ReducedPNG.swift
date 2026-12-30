import Foundation
import GraphicsCore
import zlib

/// Decode oversized opaque PNGs directly into integer area samples. Never
/// allocate the source plane. Other formats keep the native decoder's limits.
struct ReducedPNG: Hashable {
    let width, height, factor, channels: Int

    init?(_ source: Data, target: Size2D) {
        let data = Array(source.prefix(33))
        guard data.count >= 33, data.starts(with: [137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82]),
              data[24] == 8, data[25] == 0 || data[25] == 2, data[26...28].allSatisfy({ $0 == 0 }),
              let w = Int(exactly: target.width), let h = Int(exactly: target.height), w > 0, h > 0 else { return nil }
        func dimension(_ offset: Int) -> Int {
            data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        let x = dimension(16), y = dimension(20)
        guard max(x, y) <= 16384,
              x * y > 16777216, x % w == 0, y % h == 0, x / w == y / h, x / w > 1 else { return nil }
        width = w
        height = h
        factor = x / w
        channels = data[25] == 0 ? 1 : 3
    }

    private func compressed(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            var offset = 8, result = Data(), ended = false
            while offset + 12 <= p.count {
                try Task.checkCancellation()
                let n = Int(p.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian)
                guard n <= p.count - offset - 12, n < Int(UInt32.max) - 4 else { throw SVGError.invalidDocument }
                let start = offset + 8
                let crc = crc32(0, p.bindMemory(to: UInt8.self).baseAddress! + offset + 4, UInt32(n + 4))
                guard crc == p.loadUnaligned(fromByteOffset: start + n, as: UInt32.self).bigEndian else {
                    throw SVGError.invalidDocument
                }
                let tag = p.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self).bigEndian
                offset += n + 12
                switch tag {
                case 0x49484452 where offset == 33: break
                case 0x49444154 where !ended: result.append(contentsOf: p[start..<(start + n)])
                case 0x49454e44 where n == 0 && offset == p.count && !result.isEmpty: return result
                // Text, timestamp, background and grayscale chromaticities only.
                case 0x74455874, 0x74494d45, 0x624b4744, 0x6348524d:
                    guard tag != 0x6348524d || channels == 1 else { throw SVGError.invalidDocument }
                    ended = !result.isEmpty
                default: throw SVGError.invalidDocument
                }
            }
            throw SVGError.invalidDocument
        }
    }

    func decode(_ data: Data, id: ImageID, pixels: Int, work: inout Int) throws -> ImageResource {
        let stride = width * factor * channels + 1
        let area = factor * factor
        let cost = width * height * area
        // Charge both scanlines and the accumulators conservatively against
        // the remaining pixel allowance before allocating the output.
        guard cost <= work, width * height + 2 * (stride + 1) + 8 * width * channels <= pixels else {
            throw SVGError.limitExceeded
        }
        work -= cost
        let input = try compressed(data)
        var stream = z_stream()
        guard let size = UInt32(exactly: input.count),
              inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw SVGError.invalidDocument
        }
        defer { inflateEnd(&stream) }
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        try input.withUnsafeBytes { p in
            stream.next_in = UnsafeMutablePointer(mutating: p.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = size
            var row = [UInt8](repeating: 0, count: stride + 1), previous = row
            var sums = [Int](repeating: 0, count: width * channels)
            for y in 0..<(height * factor) {
                try Task.checkCancellation()
                let last = y + 1 == height * factor
                // One spare byte forces consumption of the zlib trailer.
                let status = row.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = UInt32(stride + (last ? 1 : 0))
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard last ? (status == Z_STREAM_END && stream.avail_in == 0 && stream.avail_out == 1)
                           : (status == Z_OK && stream.avail_out == 0), row[0] <= 4 else {
                    throw SVGError.invalidDocument
                }
                for i in 1..<stride {
                    let a = i > channels ? Int(row[i - channels]) : 0
                    let b = Int(previous[i])
                    let predictor: Int
                    switch row[0] {
                    case 0: predictor = 0
                    case 1: predictor = a
                    case 2: predictor = b
                    case 3: predictor = (a + b) / 2
                    default:
                        let c = i > channels ? Int(previous[i - channels]) : 0
                        let da = abs(b - c), db = abs(a - c), dc = abs(a + b - 2 * c)
                        predictor = da <= db && da <= dc ? a : (db <= dc ? b : c)
                    }
                    row[i] &+= UInt8(predictor)
                    sums[(i - 1) / (factor * channels) * channels + (i - 1) % channels] += Int(row[i])
                }
                swap(&row, &previous)
                if (y + 1) % factor == 0 {
                    for x in 0..<width {
                        for c in 0..<3 {
                            let sum = sums[x * channels + c % channels]
                            bytes[(y / factor * width + x) * 4 + c] = UInt8((sum + area / 2) / area)
                        }
                    }
                    sums = [Int](repeating: 0, count: sums.count)
                }
            }
        }
        return try ImageResource(id: id, width: width, height: height, rowBytes: width * 4,
            format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: bytes)
    }
}
