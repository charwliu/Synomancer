import EBookLayout
import EBookStyles
import Foundation
import GraphicsCore
import ImageIO
import UniformTypeIdentifiers

/// Optional host decoder for artwork formats outside the portable codec.
public enum SystemRaster {
    public static func decode(_ bytes: Data, format: EBookReference.InlineImage.Format?,
                              maxSize: Int?) -> RasterInput? {
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let type = CGImageSourceGetType(source) as String?, UTType(type)?.conforms(to: .image) == true,
              format == nil || format?.imageType.identifier == type,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...32768).contains(w), (1...32768).contains(h), w <= 32_000_000 / h else { return nil }
        let swap = (5...8).contains(info[kCGImagePropertyOrientation] as? Int ?? 1)
        let size = Size2D(width: Double(swap ? h : w), height: Double(swap ? w : h))
        guard let maxSize else { return RasterInput(size: size, pixels: nil) }
        guard maxSize > 0, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxSize, 32768)
        ] as CFDictionary), let pixels = RasterPixels(systemImage: image) else { return nil }
        return RasterInput(size: size, pixels: pixels)
    }
}
