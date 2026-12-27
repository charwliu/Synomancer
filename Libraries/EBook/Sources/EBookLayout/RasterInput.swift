internal import CBookRaster
import GraphicsCore
import EBookStyles
import Foundation

public struct RasterInput: Sendable {
    public let size: Size2D
    public let pixels: RasterPixels?
    public init(size: Size2D, pixels: RasterPixels?) {
        self.size = size
        self.pixels = pixels
    }
}

extension LayoutPublication {
    func raster(_ reference: EBookReference, maxSize: Int?) throws -> RasterInput? {
        guard let bytes = try imageData(for: reference) else { return nil }
        return decodeRaster(bytes, format: reference.inlineImage?.format, maxSize: maxSize)
    }
}

public extension LayoutPublication {
    /// The layout-only and Metal builds can inspect and decode encoded artwork
    /// directly, without loading a platform drawing framework.
    func decodeRaster(_ bytes: Data, format: EBookReference.InlineImage.Format?, maxSize: Int?) -> RasterInput? {
        Self.decodeBookRaster(bytes, format: format, maxSize: maxSize)
    }

    static func decodeBookRaster(_ bytes: Data, format: EBookReference.InlineImage.Format?, maxSize: Int?) -> RasterInput? {
        guard !Task.isCancelled, (maxSize ?? 1) > 0 else { return nil }
        let raw = bytes.withUnsafeBytes { buffer in
            book_decode_raster(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, Int32(clamping: maxSize ?? 0))
        }
        defer { book_release_raster(raw.pixels) }
        guard let type = raw.mime, format == nil || format?.rawValue == String(cString: type) else { return nil }
        let size = Size2D(width: Double(raw.width), height: Double(raw.height))
        guard maxSize != nil else { return RasterInput(size: size, pixels: nil) }
        guard let pixels = raw.pixels, !Task.isCancelled else { return nil }
        let width = Int(raw.pixelWidth), height = Int(raw.pixelHeight)
        return RasterInput(size: size, pixels: RasterPixels(width: width, height: height, bytesPerRow: width * 4,
            bytes: Data(bytes: pixels, count: width * height * 4)))
    }
}
