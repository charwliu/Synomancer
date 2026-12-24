/**
 * @file SVGSystemRenderer/Images.swift
 * @brief 提供基于 CoreGraphics 与 ImageIO 的位图上下文创建、图像解码及光栅绘制工具。
 */

import Foundation
import CoreGraphics
import ImageIO
import GraphicsCore
import SVG

/// @brief 32 位大端字节序预乘 RGBA8 位图信息标志，用于统一离屏上下文与 `CGImage` 像素格式。
let rgbaInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

/**
 * @brief 创建指定像素尺寸的 sRGB 预乘 RGBA8 离屏位图上下文。
 *
 * @param width 位图宽度（像素）。
 * @param height 位图高度（像素）。
 * @return 新分配的 `CGContext` 实例。
 * @throws SVGError.limitExceeded 当无法获取 sRGB 色彩空间或分配位图上下文失败时抛出。
 */
func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: space, bitmapInfo: rgbaInfo)
    else { throw SVGError.limitExceeded }
    return context
}

extension SVGCoreTextProvider: SVGImageDecoder {
    /// @brief 标识当前解码器关联的字体注册表作用域，用于区分图像缓存归属。
    package var imageScope: SIMD2<UInt64> { registry.scope }

    package func decode(_ bytes: Data, type: String?, id: ImageID, maxPixels: Int) throws -> ImageResource {
        try decodeSVGImage(bytes, type: type, id: id, maxPixels: maxPixels)
    }
}

#if canImport(GraphicsCoreHB)
extension SVGHarfBuzzProvider: SVGImageDecoder {
    package func decode(_ bytes: Data, type: String?, id: ImageID, maxPixels: Int) throws -> ImageResource {
        try decodeSVGImage(bytes, type: type, id: id, maxPixels: maxPixels)
    }
}
#endif

/**
 * @brief 使用 ImageIO 将 PNG、单帧 GIF 或 JPEG 原始字节解码为标准化的 sRGB 预乘 RGBA8 图像资源。
 *
 * @param bytes 原始图像编码数据。
 * @param type 可选的预期统一类型标识符（UTI）；非 `nil` 时须与文件头检测结果一致。
 * @param id 解码后生成的图像资源标识。
 * @param maxPixels 允许解码的最大总像素数上限。
 * @return 已应用 EXIF 方向变换并转换为正向预乘 RGBA8 布局的 `ImageResource`。
 * @throws 当任务被取消时抛出 `CancellationError`；格式不受支持时抛出 `SVGError.unsupported`；图像无效或元数据不匹配时抛出 `SVGError.invalidDocument`；像素尺寸超限时抛出 `SVGError.limitExceeded`。
 */
private func decodeSVGImage(_ bytes: Data, type: String?, id: ImageID, maxPixels: Int) throws -> ImageResource {
    try Task.checkCancellation()
    let uti: String
    if bytes.starts(with: [137,80,78,71,13,10,26,10]) { uti = "public.png" }
    else if bytes.starts(with: [255,216,255]) { uti = "public.jpeg" }
    else if bytes.starts(with: "GIF87a".utf8) || bytes.starts(with: "GIF89a".utf8) { uti = "com.compuserve.gif" }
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

/**
 * @brief 将 sRGB 预乘 RGBA8 像素字节数组封装为 `CGImage`。
 *
 * @param bytes 原始预乘 RGBA8 像素字节数据。
 * @param width 图像宽度（像素）。
 * @param height 图像高度（像素）。
 * @param stride 每行像素占用的字节跨度（bytesPerRow）。
 * @return 构造完成的 `CGImage` 对象。
 * @throws SVGError.invalidDocument 当创建数据提供者、色彩空间或 `CGImage` 失败时抛出。
 */
func raster(_ bytes: [UInt8], _ width: Int, _ height: Int, _ stride: Int) throws -> CGImage {
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: stride, space: space, bitmapInfo: CGBitmapInfo(rawValue: rgbaInfo),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { throw SVGError.invalidDocument }
    return image
}

/**
 * @brief 在 y 轴向下的坐标系中翻转并绘制 `CGImage` 到目标区域。
 *
 * @param image 待绘制的 `CGImage`。
 * @param frame 目标上下文中的绘制矩形区域（左上角原点、y 轴向下）。
 * @param context 目标 CoreGraphics 绘制上下文。
 * @param tiled 为 `true` 时在当前裁剪区域内以平铺方式重复绘制，否则单次绘制到 `frame`。
 */
func blit(_ image: CGImage, in frame: CGRect, to context: CGContext, tiled: Bool = false) {
    context.saveGState()
    context.translateBy(x: frame.minX, y: frame.maxY)
    context.scaleBy(x: 1, y: -1)
    context.draw(image, in: CGRect(origin: .zero, size: frame.size), byTiling: tiled)
    context.restoreGState()
}
