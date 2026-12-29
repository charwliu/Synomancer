internal import CImageCodec
import Foundation

public struct ImageInput: Sendable {
    public let size: Size2D
    public let pixels: RasterPixels?
    public let frameCount: Int
    /// Zero for untimed images and TIFF pages.
    public let durationMilliseconds: Int
    /// Total presentations, zero for indefinite playback, nil for untimed images (including TIFF).
    public let animationPlays: Int?

    public init(size: Size2D, pixels: RasterPixels?, frameCount: Int = 1, durationMilliseconds: Int = 0, animationPlays: Int? = nil) {
        self.animationPlays = animationPlays
        self.frameCount = frameCount
        self.durationMilliseconds = durationMilliseconds
        self.size = size
        self.pixels = pixels
    }
}

public enum ImageDecoder {
    /// Only unambiguous static linear RGB(A)8 PNGs can bypass display conversion.
    @_spi(Rendering) public static func isLinearPNG(_ bytes: Data) -> Bool {
        bytes.withUnsafeBytes { gc_is_linear_png($0.bindMemory(to: UInt8.self).baseAddress, $0.count) != 0 }
    }

    /// Preserve straight color for filter channel selection, including translucent texels.
    @_spi(Rendering) public static func linearPNG(_ bytes: Data, id: ImageID, maxPixels: Int) throws -> ImageResource? {
        try Task.checkCancellation()
        guard maxPixels > 0 else { return nil }
        let raw = bytes.withUnsafeBytes {
            gc_decode_linear_png($0.bindMemory(to: UInt8.self).baseAddress, $0.count, maxPixels)
        }
        guard let pixels = raw.pixels else { return nil }
        defer { gc_release_raster(pixels) }
        try Task.checkCancellation()
        let w = Int(raw.pixelWidth), h = Int(raw.pixelHeight)
        return try ImageResource(id: id, width: w, height: h, rowBytes: w * 4,
                                 format: .rgba8, space: .linearSRGB, orientation: .up,
                                 bytes: Array(UnsafeBufferPointer(start: pixels, count: w * h * 4)))
    }

    /// Returns oriented dimensions only when maxSize is nil. Otherwise decodes
    /// the selected zero-based frame as premultiplied sRGB RGBA8, without upscaling.
    public static func decode(_ bytes: Data, mimeType: String? = nil, maxSize: Int? = nil,
                              frameIndex: Int = 0) -> ImageInput? {
        guard let index = Int32(exactly: frameIndex), index >= 0, !Task.isCancelled, (maxSize ?? 1) > 0 else { return nil }
        let raw = bytes.withUnsafeBytes { buffer in
            gc_decode_raster(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, Int32(clamping: maxSize ?? 0), index)
        }
        return unpack(raw, mimeType: mimeType, metadataOnly: maxSize == nil)
    }

    fileprivate static func unpack(_ raw: GCRaster, mimeType: String?, metadataOnly: Bool,
                                   consumed: Bool = false) -> ImageInput? {
        let storage = raw.pixels.map { pointer in
            Data(bytesNoCopy: pointer, count: Int(raw.pixelWidth) * Int(raw.pixelHeight) * 4,
                 deallocator: .custom { address, _ in gc_release_raster(address.assumingMemoryBound(to: UInt8.self)) })
        }
        guard let type = raw.mime, mimeType == nil || mimeType == String(cString: type) else { return nil }
        let size = Size2D(width: Double(raw.width), height: Double(raw.height))
        func frame(_ pixels: RasterPixels?) -> ImageInput {
            ImageInput(size: size, pixels: pixels, frameCount: Int(raw.frameCount),
                        durationMilliseconds: Int(raw.durationMS),
                        animationPlays: raw.frameCount > 1 && String(cString: type) != "image/tiff" ? Int(raw.plays) : nil)
        }
        guard !metadataOnly else { return frame(nil) }
        guard let storage, consumed || !Task.isCancelled else { return nil }
        let width = Int(raw.pixelWidth), height = Int(raw.pixelHeight)
        return frame(RasterPixels(width: width, height: height, bytesPerRow: width * 4,
            bytes: storage))
    }
}

/// A single forward pass over a timed GIF, WebP or APNG. Each result owns
/// independent pixels. Create a new cursor for another pass.
public final class ImageAnimationDecoder: @unchecked Sendable {
    // The lock serializes every mutation of the opaque codec state.
    private let lock = NSLock()
    private let cursor: OpaquePointer

    public init?(_ data: Data, maxSize: Int) {
        guard maxSize > 0, !Task.isCancelled, let pointer = data.withUnsafeBytes({ bytes in
            gc_animation_create(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, Int32(clamping: maxSize))
        }) else { return nil }
        cursor = pointer
    }

    deinit { gc_animation_destroy(cursor) }

    /// Returns nil at end of stream, cancellation before entry or decode failure.
    /// Once the codec consumes a frame, always deliver it. Dropping its pixels
    /// on cancellation would silently skip a frame for the next cursor owner.
    public func next() -> ImageInput? {
        lock.lock()
        defer { lock.unlock() }
        guard !Task.isCancelled else { return nil }
        return ImageDecoder.unpack(gc_animation_next(cursor), mimeType: nil, metadataOnly: false, consumed: true)
    }
}

extension ImageDecoder {
    /// Preserve explicit PDF color components, or use embedded color to produce RGB.
    @_spi(PDFRendering) public static func jpeg2000Samples(_ data: Data, width: Int, height: Int,
                                                          components: Int?) -> Data? {
        guard !Task.isCancelled, (1...32768).contains(width), (1...32768).contains(height),
              components == nil || [1, 3, 4].contains(components) else { return nil }
        let pixels = data.withUnsafeBytes {
            gc_pdf_jpx($0.bindMemory(to: UInt8.self).baseAddress, $0.count,
                       Int32(width), Int32(height), Int32(components ?? 0))
        }
        guard let pixels else { return nil }
        return Data(bytesNoCopy: pixels, count: width * height * (components ?? 3), deallocator: .free)
    }

    /// PDF owns orientation, color conversion and the remaining content bytes.
    @_spi(PDFRendering) public static func jpegSamples(_ input: UnsafeRawBufferPointer, width: Int, height: Int,
        components: Int, transform: Int?) -> (samples: Data, consumed: Int)? {
        jpegSamples(input, width: width, height: height, components: components, transform: transform,
                    target: (width, height))
    }

    @_spi(PDFRendering) public static func jpegSamples(_ input: UnsafeRawBufferPointer, width: Int, height: Int,
        components: Int, transform: Int?, target: (width: Int, height: Int)) -> (samples: Data, consumed: Int)? {
        guard !Task.isCancelled, (1...32768).contains(width), (1...32768).contains(height),
              width * height <= 64 << 20, (1...width).contains(target.width), (1...height).contains(target.height),
              target.width * target.height <= 16 << 20, [1, 3, 4].contains(components),
              transform == nil || transform == 0 || transform == 1 else { return nil }
        var samples = Data(count: target.width * target.height * components)
        let consumed = samples.withUnsafeMutableBytes { buffer in
            gc_pdf_jpeg_target(input.bindMemory(to: UInt8.self).baseAddress, min(input.count, 32 << 20),
                        Int32(width), Int32(height), Int32(components), Int32(transform ?? -1),
                        Int32(target.width), Int32(target.height), buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
        }
        guard consumed > 0 else { return nil }
        return (samples, consumed)
    }
}
