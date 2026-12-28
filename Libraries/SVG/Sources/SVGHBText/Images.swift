import Foundation
import GraphicsCore
import SVG

extension SVGHarfBuzzProvider: SVGImageDecoder {
    package func decode(_ bytes: Data, type: String?, id: ImageID, maxPixels: Int) throws -> ImageResource {
        try decodeSVGImage(bytes, type: type, id: id, maxPixels: maxPixels)
    }
}

/**
 * @brief 使用 GraphicsCore 将 PNG、单帧 GIF、JPEG、WebP 或 TIFF 原始字节解码为标准化的 sRGB 预乘 RGBA8 图像资源。
 *
 * @param bytes 原始图像编码数据。
 * @param type 可选的预期统一类型标识符（UTI）；非 `nil` 时须与文件头检测结果一致。
 * @param id 解码后生成的图像资源标识。
 * @param maxPixels 允许解码的最大总像素数上限。
 * @return 已应用 EXIF 方向变换并转换为正向预乘 RGBA8 布局的 `ImageResource`。
 * @throws 当任务被取消时抛出 `CancellationError`；格式不受支持时抛出 `SVGError.unsupported`；图像无效或元数据不匹配时抛出 `SVGError.invalidDocument`；像素尺寸超限时抛出 `SVGError.limitExceeded`。
 */
package func decodeSVGImage(_ bytes: Data, type: String?, id: ImageID, maxPixels: Int) throws -> ImageResource {
    try Task.checkCancellation()
    let uti: String
    if bytes.starts(with: [137,80,78,71,13,10,26,10]) { uti = "public.png" }
    else if bytes.starts(with: [255,216,255]) { uti = "public.jpeg" }
    else if bytes.starts(with: "GIF87a".utf8) || bytes.starts(with: "GIF89a".utf8) { uti = "com.compuserve.gif" }
    else if bytes.starts(with: "RIFF".utf8), bytes.dropFirst(8).starts(with: "WEBP".utf8) { uti = "org.webmproject.webp" }
    else if bytes.starts(with: "II".utf8) || bytes.starts(with: "MM".utf8) { uti = "public.tiff" }
    else { throw SVGError.unsupported("image format") }
    guard type == nil || type == uti, let info = RasterDecoder.decode(bytes) else { throw SVGError.invalidDocument }
    let w = Int(info.size.width), h = Int(info.size.height)
    guard max(w, h) <= 16384, w <= maxPixels / h else { throw SVGError.limitExceeded }
    if uti == "com.compuserve.gif", info.frameCount != 1 { throw SVGError.invalidDocument }
    if uti == "public.png", hasAnimationControl(bytes) { throw SVGError.invalidDocument }
    let image = RasterDecoder.decode(bytes, maxSize: max(w, h))?.pixels
    try Task.checkCancellation()
    guard let image, image.width == w, image.height == h else { throw SVGError.invalidDocument }
    return try ImageResource(id: id, width: w, height: h, rowBytes: image.bytesPerRow,
        format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: Array(image.bytes))
}

// Preserve the single-frame SVG policy without decoding an entire animation.
private func hasAnimationControl(_ data: Data) -> Bool {
    data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        var offset = 8
        while offset + 12 <= bytes.count {
            let tag = bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self).bigEndian
            if tag == 0x6163544c { return true } // acTL
            if tag == 0x49444154 { break } // IDAT
            offset += 12 + Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian)
        }
        return false
    }
}
