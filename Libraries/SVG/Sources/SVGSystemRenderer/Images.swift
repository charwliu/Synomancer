import Foundation
import CoreGraphics
import ImageIO
import GraphicsCore
import SVG

let rgbaInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: space, bitmapInfo: rgbaInfo)
    else { throw SVGError.limitExceeded }
    return context
}

extension SVGCoreTextProvider: SVGImageDecoder {
    package var imageScope: SIMD2<UInt64> { registry.scope }

    package func decode(_ bytes: Data, type: String?, id: ImageID, maxPixels: Int) throws -> ImageResource {
        try Task.checkCancellation()
        let uti: String
        if bytes.starts(with: [137,80,78,71,13,10,26,10]) { uti = "public.png" }
        else if bytes.starts(with: [255,216,255]) { uti = "public.jpeg" }
        else { throw SVGError.unsupported("image format") }
        guard type == nil || type == uti,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == uti, CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int,
              let h = info[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0
        else { throw SVGError.invalidDocument }
        guard max(w, h) <= 16384, w <= maxPixels / h else { throw SVGError.limitExceeded }

        // Always decode the primary image at its full resolution, applying EXIF exactly once.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h), kCGImageSourceCreateThumbnailWithTransform: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              (image.width == w && image.height == h) || (image.width == h && image.height == w)
        else { throw SVGError.invalidDocument }
        let buffer = try bitmap(image.width, image.height)
        buffer.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        try Task.checkCancellation()
        guard let data = buffer.data else { throw SVGError.invalidDocument }
        return try ImageResource(id: id, width: image.width, height: image.height, rowBytes: buffer.bytesPerRow,
            format: .premultipliedRGBA8, space: .sRGB, orientation: .up,
            bytes: Array(UnsafeRawBufferPointer(start: data, count: w * h * 4)))
    }
}

func raster(_ bytes: [UInt8], _ width: Int, _ height: Int, _ stride: Int) throws -> CGImage {
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: stride, space: space, bitmapInfo: CGBitmapInfo(rawValue: rgbaInfo),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { throw SVGError.invalidDocument }
    return image
}

func blit(_ image: CGImage, in frame: CGRect, to context: CGContext, tiled: Bool = false) {
    context.saveGState()
    context.translateBy(x: frame.minX, y: frame.maxY)
    context.scaleBy(x: 1, y: -1)
    context.draw(image, in: CGRect(origin: .zero, size: frame.size), byTiling: tiled)
    context.restoreGState()
}
