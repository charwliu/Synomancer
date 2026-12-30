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
