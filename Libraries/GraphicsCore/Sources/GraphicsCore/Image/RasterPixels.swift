internal import CImageCodec
import Foundation
import zlib

/// Immutable, top-down pixels with an explicit row stride. Four-channel images
/// are premultiplied RGBA8. Coverage masks carry one byte per pixel.
public final class RasterPixels: Sendable {
    public let width, height, bytesPerRow: Int
    public let space: RGBColor.Space
    public let bytes: Data
    public let isMask: Bool

    public init?(width: Int, height: Int, bytesPerRow: Int, space: RGBColor.Space = .sRGB,
                 bytes: Data, isMask: Bool = false) {
        guard width > 0, height > 0, bytesPerRow > 0, width <= bytesPerRow / (isMask ? 1 : 4),
              height <= bytes.count / bytesPerRow else { return nil }
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.space = space
        self.bytes = bytes
        self.isMask = isMask
    }
}

extension RasterPixels {
    /// Expand decoded gray or RGB planes into top-down sRGB premultiplied pixels.
    @_spi(PDFRendering) public static func premultiplied(width: Int, height: Int, channels: Int,
                                     samples: Data, alpha: Data?) throws -> RasterPixels {
        guard width > 0, height > 0, channels == 1 || channels == 3,
              width <= Int.max / 4 / height, samples.count == width * height * channels,
              alpha == nil || alpha?.count == width * height else { throw GraphicsValueError.outOfRange }
        var bytes = Data(count: width * height * 4)
        try bytes.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            try samples.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                for i in 0..<(width * height) {
                    if i.isMultiple(of: 16384) { try Task.checkCancellation() }
                    let a = Int(alpha.map { $0[$0.startIndex + i] } ?? 255)
                    for j in 0..<3 {
                        let value = Int(src[i * channels + (channels == 1 ? 0 : j)])
                        dst[i * 4 + j] = UInt8((value * a + 127) / 255)
                    }
                    dst[i * 4 + 3] = UInt8(a)
                }
            }
        }
        guard let pixels = RasterPixels(width: width, height: height, bytesPerRow: width * 4, bytes: bytes)
        else { throw GraphicsValueError.outOfRange }
        return pixels
    }

    /// Crop to a top-down pixel rectangle. Callers select the integer edges.
    @_spi(PDFRendering) public func cropped(x: Int, y: Int, width: Int, height: Int) throws -> RasterPixels {
        guard x >= 0, y >= 0, width > 0, height > 0,
              x <= self.width - width, y <= self.height - height else { throw GraphicsValueError.outOfRange }
        let channels = isMask ? 1 : 4
        let row = width * channels
        var data = Data(count: row * height)
        try data.withUnsafeMutableBytes { dst in
            try bytes.withUnsafeBytes { src in
                for i in 0..<height {
                    try Task.checkCancellation()
                    let first = (y + i) * bytesPerRow + x * channels
                    dst.baseAddress!.advanced(by: i * row)
                        .copyMemory(from: src.baseAddress!.advanced(by: first), byteCount: row)
                }
            }
        }
        guard let result = RasterPixels(width: width, height: height, bytesPerRow: row, space: space,
                                        bytes: data, isMask: isMask) else { throw GraphicsValueError.outOfRange }
        return result
    }

    /// Rotate clockwise in top-down pixel coordinates, without resampling.
    @_spi(PDFRendering) public func rotated(quarterTurns: Int) throws -> RasterPixels {
        let turns = (quarterTurns % 4 + 4) % 4
        guard turns != 0 else { return self }
        let w = turns == 2 ? width : height, h = turns == 2 ? height : width
        let channels = isMask ? 1 : 4
        let row = w * channels
        var data = Data(count: row * h)
        try data.withUnsafeMutableBytes { dst in
            try bytes.withUnsafeBytes { src in
                for y in 0..<h {
                    try Task.checkCancellation()
                    for x in 0..<w {
                        let (sx, sy) = switch turns {
                        case 1: (y, height - 1 - x)
                        case 2: (width - 1 - x, height - 1 - y)
                        default: (width - 1 - y, x)
                        }
                        let offset = sy * bytesPerRow + sx * channels
                        dst.baseAddress!.advanced(by: y * row + x * channels)
                            .copyMemory(from: src.baseAddress!.advanced(by: offset), byteCount: channels)
                    }
                }
            }
        }
        guard let result = RasterPixels(width: w, height: h, bytesPerRow: row, space: space,
                                        bytes: data, isMask: isMask) else { throw GraphicsValueError.outOfRange }
        return result
    }

    /// Blend premultiplied sRGB pixels onto opaque white paper.
    @_spi(PDFRendering) public func onWhite() throws -> RasterPixels {
        guard !isMask, space == .sRGB else { throw GraphicsValueError.outOfRange }
        var data = bytes
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for y in 0..<height {
                try Task.checkCancellation()
                for x in 0..<width {
                    let i = y * bytesPerRow + 4 * x
                    let paper = 255 - Int(buffer[i + 3])
                    for c in 0..<3 { buffer[i + c] = UInt8(clamping: Int(buffer[i + c]) + paper) }
                    buffer[i + 3] = 255
                }
            }
        }
        guard let output = RasterPixels(width: width, height: height, bytesPerRow: bytesPerRow, bytes: data)
        else { throw GraphicsValueError.outOfRange }
        return output
    }

    /// Return unassociated RGB and optional coverage. Zero hidden color samples.
    @_spi(PDFRendering) public func unassociatedSamples() throws -> ([UInt8], [UInt8]?) {
        guard !isMask else { throw GraphicsValueError.outOfRange }
        return try bytes.withUnsafeBytes {
            try Self.unassociatedSamples(width: width, height: height, rgba: $0, stride: bytesPerRow)
        }
    }

    @_spi(PDFRendering) public static func unassociatedSamples(width w: Int, height h: Int, rgba bytes: UnsafeRawBufferPointer,
                      stride: Int? = nil, preserveAlpha: Bool = false) throws -> ([UInt8], [UInt8]?) {
        guard w > 0, h > 0, w <= bytes.count / 4 else { throw GraphicsValueError.outOfRange }
        let row = stride ?? w * 4
        guard row >= 4 * w, h <= bytes.count / row else { throw GraphicsValueError.outOfRange }
        var samples = [UInt8](repeating: 0, count: 3 * w * h)
        var alpha = [UInt8](repeating: 255, count: w * h)
        for i in 0..<(w * h) {
            if i.isMultiple(of: 16384) { try Task.checkCancellation() }
            let offset = (i / w) * row + (i % w) * 4
            let a = Int(bytes[offset + 3])
            alpha[i] = UInt8(a)
            if a > 0 {
                for j in 0..<3 {
                    samples[i * 3 + j] = UInt8(clamping: (Int(bytes[offset + j]) * 255 + a / 2) / a)
                }
            }
        }
        return (samples, !preserveAlpha && alpha.allSatisfy { $0 == 255 } ? nil : alpha)
    }
}

extension RasterPixels {
    /// Encode top-down sRGB pixels as PNG without allocating a straight-alpha copy.
    @_spi(PDFRendering) public func pngData() throws -> Data {
        guard space == .sRGB, !isMask, let w = UInt32(exactly: width), let h = UInt32(exactly: height),
              w <= Int32.max, h <= Int32.max, width <= (Int(UInt32.max) - 1) / 4
        else { throw GraphicsValueError.outOfRange }

        func packed(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        var data = Data([137, 80, 78, 71, 13, 10, 26, 10])
        func append(_ name: String, _ contents: UnsafeRawBufferPointer) {
            let type = Array(name.utf8)
            let seed = crc32(0, type, uInt(type.count))
            let crc = contents.isEmpty ? seed
                : crc32(seed, contents.bindMemory(to: UInt8.self).baseAddress, uInt(contents.count))
            data.append(packed(UInt32(contents.count)))
            data.append(contentsOf: type)
            data.append(contents.bindMemory(to: UInt8.self))
            data.append(packed(UInt32(crc)))
        }
        let header = packed(w) + packed(h) + Data([8, 6, 0, 0, 0])
        header.withUnsafeBytes { append("IHDR", $0) }
        Data([0]).withUnsafeBytes { append("sRGB", $0) }

        var stream = z_stream()
        guard deflateInit_(&stream, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw GraphicsValueError.outOfRange }
        defer { deflateEnd(&stream) }
        var row = [UInt8](repeating: 0, count: width * 4 + 1)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        func encode(_ input: inout [UInt8], finish: Bool = false) throws {
            try input.withUnsafeMutableBufferPointer { input in
                stream.next_in = input.baseAddress
                stream.avail_in = uInt(input.count)
                repeat {
                    let status = buffer.withUnsafeMutableBufferPointer { output in
                        stream.next_out = output.baseAddress
                        stream.avail_out = uInt(output.count)
                        let result = deflate(&stream, finish ? Z_FINISH : Z_NO_FLUSH)
                        let written = output.count - Int(stream.avail_out)
                        if written > 0 { append("IDAT", UnsafeRawBufferPointer(start: output.baseAddress, count: written)) }
                        return result
                    }
                    if status == Z_STREAM_END { return }
                    guard status == Z_OK else { throw GraphicsValueError.outOfRange }
                } while finish || stream.avail_in != 0
            }
        }
        try bytes.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            for y in 0..<height {
                try Task.checkCancellation()
                row[0] = 1 // Sub filter over straight RGBA.
                let first = y * bytesPerRow
                var previous = SIMD4<UInt8>.zero
                for x in 0..<width {
                    let i = first + 4 * x
                    let a = Int(source[i + 3])
                    var pixel = SIMD4<UInt8>(0, 0, 0, UInt8(a))
                    if a == 255 {
                        for c in 0..<3 { pixel[c] = source[i + c] }
                    } else if a > 0 {
                        for c in 0..<3 { pixel[c] = UInt8(clamping: (Int(source[i + c]) * 255 + a / 2) / a) }
                    }
                    for c in 0..<4 { row[1 + 4 * x + c] = pixel[c] &- previous[c] }
                    previous = pixel
                }
                try encode(&row)
            }
        }
        var end = [UInt8]()
        try encode(&end, finish: true)
        append("IEND", UnsafeRawBufferPointer(start: nil, count: 0))
        return data
    }
}

extension RasterPixels {
    @_spi(PDFRendering) public static func jpeg(rgb: [UInt8], width: Int, height: Int, quality: Double) throws -> Data {
        try Task.checkCancellation()
        guard let w = Int32(exactly: width), let h = Int32(exactly: height), (0...1).contains(quality)
        else { throw GraphicsValueError.outOfRange }
        var length = 0
        guard let bytes = gc_encode_rgb_jpeg(rgb, rgb.count, w, h, Int32((quality * 100).rounded()), &length)
        else { throw GraphicsValueError.outOfRange }
        return Data(bytesNoCopy: bytes, count: length, deallocator: .free)
    }
}

extension RasterPixels {
    /// Pack a top-down RGBX tile and replace every pixel touched by a mask.
    /// Masks and the tile origin use the same global pixel grid.
    @_spi(PDFRendering) public static func opaqueRGB(width: Int, height: Int, rgbx: UnsafeRawBufferPointer,
                                 stride: Int, origin: Point2D, masks: [Rect2D], gray: UInt8) throws -> [UInt8] {
        guard width > 0, height > 0, stride > 0, width <= stride / 4, height <= rgbx.count / stride,
              origin.x.isFinite, origin.y.isFinite else { throw GraphicsValueError.outOfRange }
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            try Task.checkCancellation()
            for x in 0..<width {
                let src = y * stride + x * 4, dst = (y * width + x) * 3
                for c in 0..<3 { rgb[dst + c] = rgbx[src + c] }
            }
        }
        for mask in masks {
            try Task.checkCancellation()
            let x = mask.origin.x - origin.x, y = mask.origin.y - origin.y
            let endX = x + mask.size.width, endY = y + mask.size.height
            guard x.isFinite, y.isFinite, endX.isFinite, endY.isFinite, endX >= x, endY >= y
            else { throw GraphicsValueError.outOfRange }
            guard endX > x, endY > y, endX > 0, endY > 0, x < Double(width), y < Double(height) else { continue }
            let left = Int(max(0, floor(x))), right = Int(min(Double(width), ceil(endX)))
            for row in Int(max(0, floor(y)))..<Int(min(Double(height), ceil(endY))) {
                let offset = row * width
                for i in (offset + left) * 3..<(offset + right) * 3 { rgb[i] = gray }
            }
        }
        return rgb
    }
}

/// A top-down premultiplied sRGB bitmap for combining bounded render results.
@_spi(PDFRendering) public struct RasterCanvas {
    public let width, height: Int
    private var data: Data

    public init(width: Int, height: Int, background: SIMD4<UInt8> = .zero) throws {
        guard (1...8192).contains(width), (1...8192).contains(height), width * height <= 16 << 20 else {
            throw GraphicsValueError.outOfRange
        }
        self.width = width
        self.height = height
        data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { $0.bindMemory(to: SIMD4<UInt8>.self).initialize(repeating: background) }
    }

    public func pixels() throws -> RasterPixels {
        guard let image = RasterPixels(width: width, height: height, bytesPerRow: width * 4, bytes: data) else {
            throw GraphicsValueError.outOfRange
        }
        return image
    }

    /// Draw an already sampled tile without scaling it.
    public mutating func draw(_ image: RasterPixels, x: Int, y: Int) throws {
        guard image.space == .sRGB, !image.isMask else { throw GraphicsValueError.outOfRange }
        guard x < width, y < height, x > -image.width, y > -image.height else { return }
        let left = max(0, x), top = max(0, y)
        let right = min(width, x + image.width), bottom = min(height, y + image.height)
        let stride = width * 4
        try data.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            try image.bytes.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                for row in top..<bottom {
                    try Task.checkCancellation()
                    let src = (row - y) * image.bytesPerRow - x * 4
                    let dst = row * stride
                    for column in left..<right {
                        let i = src + column * 4, j = dst + column * 4
                        let alpha = Int(source[i + 3])
                        if alpha == 0 { continue }
                        for channel in 0..<4 {
                            let under = (Int(destination[j + channel]) * (255 - alpha) + 127) / 255
                            destination[j + channel] = UInt8(clamping: Int(source[i + channel]) + under)
                        }
                    }
                }
            }
        }
    }

    /// Sample a premultiplied image into a possibly fractional pixel rectangle.
    public mutating func draw(_ image: RasterPixels, in rect: Rect2D) throws {
        guard image.space == .sRGB, !image.isMask else { throw GraphicsValueError.outOfRange }
        let x = rect.origin.x, y = rect.origin.y, w = rect.size.width, h = rect.size.height
        guard x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else {
            throw GraphicsValueError.outOfRange
        }
        let left = Int(min(Double(width), max(0, ceil(x - 0.5))))
        let top = Int(min(Double(height), max(0, ceil(y - 0.5))))
        let right = Int(min(Double(width), max(0, ceil(x + w - 0.5))))
        let bottom = Int(min(Double(height), max(0, ceil(y + h - 0.5))))
        guard left < right, top < bottom else { return }
        let stride = width * 4
        try data.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            try image.bytes.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                for row in top..<bottom {
                    try Task.checkCancellation()
                    let v = min(Double(image.height - 1), max(0, (Double(row) + 0.5 - y) / h * Double(image.height) - 0.5))
                    let r = Int(v), next = min(r + 1, image.height - 1)
                    let fy = v - Double(r)
                    for column in left..<right {
                        let u = min(Double(image.width - 1), max(0, (Double(column) + 0.5 - x) / w * Double(image.width) - 0.5))
                        let c = Int(u), fx = u - Double(c)
                        let a = r * image.bytesPerRow + 4 * c
                        let b = next * image.bytesPerRow + 4 * c
                        let step = c + 1 < image.width ? 4 : 0
                        func sample(_ channel: Int) -> Int {
                            let upper = Double(source[a + channel]) * (1 - fx) + Double(source[a + step + channel]) * fx
                            let lower = Double(source[b + channel]) * (1 - fx) + Double(source[b + step + channel]) * fx
                            return Int((upper * (1 - fy) + lower * fy).rounded())
                        }
                        let alpha = sample(3)
                        let dst = row * stride + 4 * column
                        if alpha > 0 {
                            for channel in 0..<4 {
                                let under = (Int(destination[dst + channel]) * (255 - alpha) + 127) / 255
                                destination[dst + channel] = UInt8(clamping: sample(channel) + under)
                            }
                        }
                    }
                }
            }
        }
    }
}
