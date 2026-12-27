internal import CRasterCodec
import Foundation

public struct RasterInput: Sendable {
    public let size: Size2D
    public let pixels: RasterPixels?
    public init(size: Size2D, pixels: RasterPixels?) {
        self.size = size
        self.pixels = pixels
    }
}

public enum RasterDecoder {
    /// Returns oriented dimensions only when maxSize is nil. Otherwise decodes
    /// the first frame as premultiplied sRGB RGBA8, without upscaling.
    public static func decode(_ bytes: Data, mimeType: String? = nil, maxSize: Int? = nil) -> RasterInput? {
        guard !Task.isCancelled, (maxSize ?? 1) > 0 else { return nil }
        let raw = bytes.withUnsafeBytes { buffer in
            gc_decode_raster(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, Int32(clamping: maxSize ?? 0))
        }
        let storage = raw.pixels.map { pointer in
            Data(bytesNoCopy: pointer, count: Int(raw.pixelWidth) * Int(raw.pixelHeight) * 4,
                 deallocator: .custom { address, _ in gc_release_raster(address.assumingMemoryBound(to: UInt8.self)) })
        }
        guard let type = raw.mime, mimeType == nil || mimeType == String(cString: type) else { return nil }
        let size = Size2D(width: Double(raw.width), height: Double(raw.height))
        guard maxSize != nil else { return RasterInput(size: size, pixels: nil) }
        guard let storage, !Task.isCancelled else { return nil }
        let width = Int(raw.pixelWidth), height = Int(raw.pixelHeight)
        return RasterInput(size: size, pixels: RasterPixels(width: width, height: height, bytesPerRow: width * 4,
            bytes: storage))
    }
}
