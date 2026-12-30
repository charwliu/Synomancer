internal import CImageCodec
import Foundation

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
    public static func premultiplied(width: Int, height: Int, channels: Int,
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

    /// Return unassociated RGB and optional coverage. Zero hidden color samples.
    public func unassociatedSamples() throws -> ([UInt8], [UInt8]?) {
        guard !isMask else { throw GraphicsValueError.outOfRange }
        return try bytes.withUnsafeBytes {
            try Self.unassociatedSamples(width: width, height: height, rgba: $0, stride: bytesPerRow)
        }
    }

    public static func unassociatedSamples(width w: Int, height h: Int, rgba bytes: UnsafeRawBufferPointer,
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
    public static func opaqueRGB(width: Int, height: Int, rgbx: UnsafeRawBufferPointer,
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
