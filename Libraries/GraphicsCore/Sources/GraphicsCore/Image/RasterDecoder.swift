internal import CRasterCodec
import Foundation

public struct RasterInput: Sendable {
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

public enum RasterDecoder {
    /// Returns oriented dimensions only when maxSize is nil. Otherwise decodes
    /// the selected zero-based frame as premultiplied sRGB RGBA8, without upscaling.
    public static func decode(_ bytes: Data, mimeType: String? = nil, maxSize: Int? = nil,
                              frameIndex: Int = 0) -> RasterInput? {
        guard let index = Int32(exactly: frameIndex), index >= 0, !Task.isCancelled, (maxSize ?? 1) > 0 else { return nil }
        let raw = bytes.withUnsafeBytes { buffer in
            gc_decode_raster(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, Int32(clamping: maxSize ?? 0), index)
        }
        let storage = raw.pixels.map { pointer in
            Data(bytesNoCopy: pointer, count: Int(raw.pixelWidth) * Int(raw.pixelHeight) * 4,
                 deallocator: .custom { address, _ in gc_release_raster(address.assumingMemoryBound(to: UInt8.self)) })
        }
        guard let type = raw.mime, mimeType == nil || mimeType == String(cString: type) else { return nil }
        let size = Size2D(width: Double(raw.width), height: Double(raw.height))
        func frame(_ pixels: RasterPixels?) -> RasterInput {
            RasterInput(size: size, pixels: pixels, frameCount: Int(raw.frameCount),
                        durationMilliseconds: Int(raw.durationMS),
                        animationPlays: raw.frameCount > 1 && String(cString: type) != "image/tiff" ? Int(raw.plays) : nil)
        }
        guard maxSize != nil else { return frame(nil) }
        guard let storage, !Task.isCancelled else { return nil }
        let width = Int(raw.pixelWidth), height = Int(raw.pixelHeight)
        return frame(RasterPixels(width: width, height: height, bytesPerRow: width * 4,
            bytes: storage))
    }
}
