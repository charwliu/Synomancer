/**
 * @file SVGSystemRenderer/Images.swift
 * @brief 提供基于 CoreGraphics 与 GraphicsCore 的位图上下文创建、图像解码及光栅绘制工具。
 */

import Foundation
import CoreGraphics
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

#if canImport(GraphicsCoreHB)
extension SVGHarfBuzzProvider: SVGImageDecoder {
    package func decode(_ bytes: Data, type: String?, id: ImageID, maxPixels: Int) throws -> ImageResource {
        try decodeSVGImage(bytes, type: type, id: id, maxPixels: maxPixels)
    }
}
#endif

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
    if uti == "com.compuserve.gif", !singleGIFFrame(bytes) { throw SVGError.invalidDocument }
    if uti == "public.png", hasAnimationControl(bytes) { throw SVGError.invalidDocument }
    let image = RasterDecoder.decode(bytes, maxSize: max(w, h))?.pixels
    try Task.checkCancellation()
    guard let image, image.width == w, image.height == h else { throw SVGError.invalidDocument }
    return try ImageResource(id: id, width: w, height: h, rowBytes: image.bytesPerRow,
        format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: Array(image.bytes))
}

// Preserve the single-frame SVG policy without decoding an entire animation.
private func singleGIFFrame(_ data: Data) -> Bool {
    data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        func palette(_ flags: UInt8) -> Int { flags & 128 == 0 ? 0 : 6 << Int(flags & 7) }
        guard bytes.count >= 13 else { return false }
        var offset = 13 + palette(bytes[10]), found = false
        while offset < bytes.count {
            switch bytes[offset] {
            case 0x3b: return found
            case 0x21: offset += 2 // extension and label
            case 0x2c:
                guard !found, offset + 10 <= bytes.count else { return false }
                found = true
                offset += 11 + palette(bytes[offset + 9]) // descriptor, palette and LZW code size
            default: return false
            }
            while offset < bytes.count {
                let size = Int(bytes[offset])
                offset += size + 1
                if size == 0 { break }
            }
        }
        return false
    }
}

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

// Intersect the unit device pixel with the four source bounds. Work relative
// to its center so large device translations don't affect the area sum.
private func imageCoverage(_ p: CGPoint, _ inverse: CGAffineTransform, _ size: CGSize) -> Double {
    let dx = (abs(inverse.a) + abs(inverse.c)) / 2
    let dy = (abs(inverse.b) + abs(inverse.d)) / 2
    let x = min(p.x, size.width - p.x), y = min(p.y, size.height - p.y)
    if x >= dx && y >= dy { return 1 }
    if x <= -dx || y <= -dy { return 0 }
    var polygon = [CGPoint(x: -0.5, y: -0.5), CGPoint(x: 0.5, y: -0.5),
                   CGPoint(x: 0.5, y: 0.5), CGPoint(x: -0.5, y: 0.5)]
    func clip(_ a: Double, _ b: Double, _ c: Double) {
        guard var last = polygon.last else { return }
        var result: [CGPoint] = []
        var d = a * last.x + b * last.y + c
        for point in polygon {
            let next = a * point.x + b * point.y + c
            if (d < 0) != (next < 0) {
                let t = d / (d - next)
                result.append(CGPoint(x: last.x + t * (point.x - last.x), y: last.y + t * (point.y - last.y)))
            }
            if next >= 0 { result.append(point) }
            last = point
            d = next
        }
        polygon = result
    }
    if x < dx {
        clip(inverse.a, inverse.c, p.x)
        clip(-inverse.a, -inverse.c, size.width - p.x)
    }
    if y < dy {
        clip(inverse.b, inverse.d, p.y)
        clip(-inverse.b, -inverse.d, size.height - p.y)
    }
    guard var last = polygon.last else { return 0 }
    var twiceArea = 0.0
    for point in polygon {
        twiceArea += last.x * point.y - last.y * point.x
        last = point
    }
    return min(1, abs(twiceArea) / 2)
}

extension Planner {
    // Use the same center samples and monotone magnification weights as MVG.
    func drawResampledImage(_ image: ImageResource, in rect: CGRect, nearest: Bool, to ctx: CGContext) throws -> Bool {
        let device = ctx.ctm
        guard image.format == .premultipliedRGBA8,
              rect.width > 0, rect.height > 0 else { return false }
        // A mirror or a quarter turn still maps the image to a device rectangle.
        let aligned = (device.b == 0 && device.c == 0) || (device.a == 0 && device.d == 0)
        let bounds = rect.applying(device)
        // Filter bounds can lose one ULP of their extent during scaling.
        // A flipped CTM can leave that same residue at an origin near zero.
        if aligned && nearest {
            func integralEdges(_ low: CGFloat, _ high: CGFloat, _ extent: CGFloat) -> Bool {
                extent >= 1 && abs(low - low.rounded()) <= extent.ulp
                    && abs(high - high.rounded()) <= extent.ulp
            }
            // Only exact integral spans establish a rational tie. For those,
            // a pixel center hits an internal boundary iff the reduced
            // source/destination ratio has an even numerator.
            func hasTie(_ source: Int, _ extent: CGFloat) -> Bool {
                guard let count = Int(exactly: extent), count > 0 else { return false }
                return source.trailingZeroBitCount > count.trailingZeroBitCount
            }
            if integralEdges(bounds.minX, bounds.maxX, bounds.width),
               integralEdges(bounds.minY, bounds.maxY, bounds.height),
               !hasTie(image.width, device.a == 0 ? bounds.height : bounds.width),
               !hasTie(image.height, device.a == 0 ? bounds.width : bounds.height) { return false }
        }
        // Integral edges remove the coverage calculation, not the need to
        // interpolate between texels. A single texel has no transitions.
        if aligned && image.width == 1 && image.height == 1 && bounds == bounds.integral { return false }
        let size = CGSize(width: image.width, height: image.height)
        let map = device.translatedBy(x: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / size.width, y: rect.height / size.height)
        // Keep the full device span: dividing by a rounded texel width can
        // turn the exact midpoint of 17 pixels into 7.000000000000001.
        let spanX = (device.a == 0 ? device.b : device.a) * rect.width
        let spanY = (device.d == 0 ? device.c : device.d) * rect.height
        let inverse = map.inverted()
        let fx = inverse.a * inverse.a + inverse.c * inverse.c
        let fy = inverse.b * inverse.b + inverse.d * inverse.d
        // At 1:1 only an integral, axis-aligned frame can bypass both
        // linear interpolation and fractional edge coverage.
        if fx == 1 && fy == 1 && aligned && bounds == bounds.integral { return false }
        // Match Metal's texel-center rule at every reduction ratio.
        // Quartz otherwise switches to area averaging beyond 2:1.
        let areaScale = abs(map.a * map.d - map.b * map.c)
        guard areaScale > 0, areaScale.isFinite, fx.isFinite, fy.isFinite,
              inverse.tx.isFinite, inverse.ty.isFinite else { return false }
        let pixels = rect.intersection(ctx.boundingBoxOfClipPath).applying(device).integral
        guard let w = Int(exactly: pixels.width), let h = Int(exactly: pixels.height),
              (1...32768).contains(w), (1...32768).contains(h), w <= remaining / 4 / h else { return false }
        let fullCoverage = aligned && bounds.contains(pixels)
        let buffer = try deviceSurface(pixels, transform: .identity)
        guard let output = buffer.data else { throw SVGError.limitExceeded }
        func weight(_ t: Double, _ footprint: Double) -> Double {
            t + (t * t * (3 - 2 * t) - t) * max(0, 1 - footprint)
        }
        try image.bytes.withUnsafeBytes { bytes in
            func sample(_ i: Int, _ j: Int) -> SIMD4<Double> {
                SIMD4<Double>(bytes.loadUnaligned(fromByteOffset: j * image.rowBytes + i * 4, as: SIMD4<UInt8>.self))
            }
            for row in 0..<h {
                try Task.checkCancellation()
                let line = output + row * buffer.bytesPerRow
                let y = pixels.maxY - Double(row) - 1
                let height = max(0, min(y + 1, bounds.maxY) - max(y, bounds.minY))
                for col in 0..<w {
                    let x = pixels.minX + Double(col)
                    let p = CGPoint(x: x + 0.5, y: y + 0.5).applying(inverse)
                    let area: Double
                    if fullCoverage {
                        area = 1
                    } else if aligned {
                        area = height * max(0, min(x + 1, bounds.maxX) - max(x, bounds.minX))
                    } else {
                        area = imageCoverage(p, inverse, size)
                    }
                    guard area > 0 else { continue }
                    let color: SIMD4<Double>
                    if nearest {
                        // Clamp partially covered pixels whose centers lie outside the image.
                        // Subtract the origin before division to preserve exact ties.
                        let source: CGPoint
                        if aligned {
                            let dx = x + 0.5 - map.tx, dy = y + 0.5 - map.ty
                            source = CGPoint(x: (map.a == 0 ? dy : dx) * size.width / spanX,
                                             y: (map.a == 0 ? dx : dy) * size.height / spanY)
                        } else {
                            source = p
                        }
                        // Equidistant texels use the lower source index.
                        let i = Int(min(size.width - 1, max(0, ceil(source.x) - 1)))
                        let j = Int(min(size.height - 1, max(0, ceil(source.y) - 1)))
                        color = sample(i, j)
                    } else {
                        let u = min(size.width - 1, max(0, p.x - 0.5)), v = min(size.height - 1, max(0, p.y - 0.5))
                        let i = Int(u), j = Int(v), right = min(i + 1, image.width - 1), bottom = min(j + 1, image.height - 1)
                        let tx = weight(u - Double(i), fx), ty = weight(v - Double(j), fy)
                        let a = sample(i, j) * (1 - tx) + sample(right, j) * tx
                        let b = sample(i, bottom) * (1 - tx) + sample(right, bottom) * tx
                        color = a * (1.0 - ty) + b * ty
                    }
                    let value: SIMD4<Double> = (color * area).rounded(.toNearestOrAwayFromZero)
                    line.storeBytes(of: SIMD4<UInt8>(value), toByteOffset: col * 4, as: SIMD4<UInt8>.self)
                }
            }
        }
        guard let result = buffer.makeImage() else { throw SVGError.limitExceeded }
        ctx.concatenate(device.inverted())
        ctx.interpolationQuality = .none
        ctx.draw(result, in: pixels)
        return true
    }
}
