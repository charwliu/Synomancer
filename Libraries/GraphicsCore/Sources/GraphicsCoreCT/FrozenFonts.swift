/**
 * @file FrozenFonts.swift
 * @brief 实现冻结字体资源以及单个 CoreText 字体的度量、矢量轮廓与光栅位图提取。
 */

import CoreText
import Foundation
@_spi(FontTables) import GraphicsCore
import GraphicsCoreCG

/**
 * @brief 基于 CoreText 的不可变字体资源实现，用于在渲染阶段安全查询字体度量与字形资源。
 */
struct FrozenFonts: FontResources {
    /// @brief 所属字体注册表的作用域令牌，用于校验 `FontID` 归属。
    let scope: SIMD2<UInt64>
    /// @brief 资源集合持有的字体 ID 到原生字体封装的映射表。
    let faces: [FontID: NativeFace]
    /// @brief 当前资源集合中包含的所有字体标识集合。
    var fonts: Set<FontID> { Set(faces.keys) }

    /**
     * @brief 在当前资源集合中查找指定 `FontID` 对应的 `NativeFace`。
     *
     * @param id 待查找的字体标识。
     * @return 匹配的 `NativeFace` 实例。
     * @throws 当 `id` 不属于当前作用域时抛出 `FontError.wrongScope`；当资源集合中不存在该字体时抛出 `FontError.invalidResource`。
     */
    private func lookup(_ id: FontID) throws -> NativeFace {
        guard id.scope == scope else { throw FontError.wrongScope }
        guard let face = faces[id] else { throw FontError.invalidResource }
        return face
    }

    /**
     * @brief 获取指定字体 ID 的 `FontFace` 描述及其归一化度量信息。
     *
     * @param id 目标字体标识。
     * @return 包含字体标识与度量的 `FontFace`。
     * @throws 当作用域不匹配或字体不存在时抛出 `FontError`。
     */
    func face(_ id: FontID) throws -> FontFace {
        let face = try lookup(id)
        return FontFace(id: id, metrics: face.metrics, baselines: face.baselines)
    }

    /**
     * @brief 提取指定字形在 1 em 归一化坐标系下的矢量轮廓路径。
     *
     * @param glyph 目标字形编号。
     * @param font 所属字体标识。
     * @return 矢量路径元素数组；若字形仅支持位图/彩色渲染则返回 `nil`。
     * @throws 当字体查找失败、字形编号无效、路径转换失败或任务被取消时抛出相应错误。
     */
    func outline(_ glyph: GraphicsCore.GlyphID, in font: FontID) throws -> [PathElement2D]? {
        try lookup(font).outline(glyph)
    }

    /**
     * @brief 按指定像素每 em（pixelsPerEm）分辨率将字形光栅化为位图图像。
     *
     * @param glyph 目标字形编号。
     * @param font 所属字体标识。
     * @param pixelsPerEm 目标渲染尺寸（每 em 对应的像素数）。
     * @return 光栅化后的 `GlyphImage`。
     * @throws 当字体查找失败、尺寸非法或超限、字形无可视墨迹、绘制失败或任务被取消时抛出相应错误。
     */
    func bitmap(_ glyph: GraphicsCore.GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        try lookup(font).bitmap(glyph, size: pixelsPerEm)
    }

    func nativeFont(_ id: FontID) throws -> CTFont {
        try lookup(id).font
    }
}

/**
 * @brief 单个不可变 `CTFont` 的线程安全封装，提供归一化字体度量、带缓存的字形轮廓提取及位图光栅化。
 *
 * @note 资源集合和租约均强引用实际的不可变 `CTFont` 实例，从而保留文档内嵌字体等非全局注册数据。
 */
final class NativeFace: @unchecked Sendable {
    /// @brief 底层不可变的 CoreText 字体实例。
    let font: CTFont
    /// @brief 按字号归一化到 em 空间的字体度量信息。
    let metrics: FontMetrics
    let baselines: OpenTypeBaselines?
    /// @brief 保护字形轮廓缓存字典与计数器的互斥锁。
    private let lock = NSLock()
    /// @brief 已提取的字形归一化轮廓路径缓存，键为原生 `CGGlyph`。
    private var paths = [CGGlyph: [PathElement2D]]()
    /// @brief 当前轮廓缓存中累计存储的 `PathElement2D` 元素总数，用于限制缓存内存占用。
    private var elementCount = 0

    /**
     * @brief 基于给定的 `CTFont` 初始化原生字体封装并计算归一化字体度量。
     *
     * @param font 有效的 CoreText 字体实例。
     * @throws 当字体字号非有限或不大于 0 时抛出 `FontError.invalidResource`；当字体矩阵非法或度量值构建失败时抛出相应错误。
     */
    init(_ font: CTFont) throws {
        let size = CTFontGetSize(font)
        guard size.isFinite, size > 0 else { throw FontError.invalidResource }
        _ = try GraphicsCG.transform(CTFontGetMatrix(font))
        self.font = font
        metrics = try FontMetrics(unitsPerEm: Int(CTFontGetUnitsPerEm(font)),
                                  ascent: CTFontGetAscent(font) / size,
                                  descent: CTFontGetDescent(font) / size,
                                  leading: CTFontGetLeading(font) / size,
                                  capHeight: CTFontGetCapHeight(font) / size,
                                  xHeight: CTFontGetXHeight(font) / size)
        baselines = CTFontCopyTable(font, CTFontTableTag(0x42415345), []).flatMap { OpenTypeBaselines($0 as Data) }
    }

    /**
     * @brief 校验 `GraphicsCore.GlyphID` 并转换为当前字体范围内的有效 `CGGlyph`。
     *
     * @param id 待校验的字形标识。
     * @return 有效的非零 `CGGlyph` 编号。
     * @throws 当任务被取消时抛出取消错误；当编号无法表示、为 0（`.notdef`）或超出字体字形总数时抛出 `FontError.missingGlyph`。
     */
    private func checked(_ id: GraphicsCore.GlyphID) throws -> CGGlyph {
        try Task.checkCancellation()
        guard let glyph = CGGlyph(exactly: id.value), glyph != 0, glyph < CTFontGetGlyphCount(font)
        else { throw FontError.missingGlyph }
        return glyph
    }

    /**
     * @brief 提取并缓存指定字形在 1 em 向下 Y 轴坐标系下的矢量轮廓路径。
     *
     * @param id 目标字形标识。
     * @return 转换后的 `PathElement2D` 数组；对于彩色字形或仅有位图墨迹的字形返回 `nil`；对于空白字形返回空数组。
     * @throws 当字形无效、路径转换失败或任务被取消时抛出相应错误。
     */
    func outline(_ id: GraphicsCore.GlyphID) throws -> [PathElement2D]? {
        var glyph = try checked(id)
        if let cached = lock.withLock({ paths[glyph] }) { return cached }
        let scale = 1 / CTFontGetSize(font)
        var flip = CGAffineTransform(scaleX: scale, y: -scale)
        let path = CTFontCreatePathForGlyph(font, glyph, &flip)
        if path?.isEmpty != false || CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) {
            let box = CTFontGetBoundingRectsForGlyphs(font, .default, &glyph, nil, 1)
            if !box.isEmpty { return nil }
        }
        let elements = try path.map(GraphicsCG.path) ?? []
        try Task.checkCancellation()
        lock.withLock {
            guard paths[glyph] == nil, paths.count < 4096,
                  elements.count <= 65536 - elementCount else { return }
            paths[glyph] = elements
            elementCount += elements.count
        }
        return elements
    }

    /**
     * @brief 按指定像素字号将字形光栅化为 8 位灰度掩码或预乘 sRGBA 位图。
     *
     * @param id 目标字形标识。
     * @param size 光栅化字号（单位：像素/em）。
     * @return 包含像素缓冲区与 em 空间包围盒的 `GlyphImage`。
     * @throws 当字形缺失时抛出 `FontError.missingGlyph`；当字号非正或非有限时抛出 `FontError.invalidResource`；当字号、图像宽高或缓冲区字节数超限时抛出 `FontError.limitExceeded`；当字形无墨迹或无法创建图形上下文时抛出 `FontError.unsupported`；当任务被取消时抛出取消错误。
     */
    func bitmap(_ id: GraphicsCore.GlyphID, size: Double) throws -> GlyphImage {
        var glyph = try checked(id)
        guard size > 0, size.isFinite else { throw FontError.invalidResource }
        guard size <= 16384 else { throw FontError.limitExceeded }
        let scaled = CTFontCreateCopyWithAttributes(font, size, nil, nil)
        let ink = CTFontGetBoundingRectsForGlyphs(scaled, .default, &glyph, nil, 1)
        guard !ink.isEmpty else { throw FontError.unsupported }
        let box = ink.integral.insetBy(dx: -2, dy: -2)
        let color = CTFontGetSymbolicTraits(scaled).contains(.traitColorGlyphs)
        let stride = color ? 4 : 1
        guard let width = Int(exactly: box.width), let height = Int(exactly: box.height),
              (1...16384).contains(width), (1...16384).contains(height),
              width * height * stride <= 64 << 20 else { throw FontError.limitExceeded }
        let bounds = try GraphicsCG.rect(CGRect(x: box.minX / size, y: -box.maxY / size,
                                                width: box.width / size, height: box.height / size))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw FontError.unsupported }
        let info = color ? CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                         : CGImageAlphaInfo.none.rawValue
        var bytes = [UInt8](repeating: 0, count: width * height * stride)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * stride,
                                          space: color ? space : CGColorSpaceCreateDeviceGray(), bitmapInfo: info)
            else { throw FontError.unsupported }
            context.setShouldSmoothFonts(false)
            context.setFillColor(gray: 1, alpha: 1)
            var origin = CGPoint(x: -box.minX, y: -box.minY)
            CTFontDrawGlyphs(scaled, &glyph, &origin, 1, context)
        }
        try Task.checkCancellation()
        return try GlyphImage(format: color ? .premultipliedSRGBA8 : .alpha8, width: width,
                              height: height, bytes: bytes, emBounds: bounds)
    }
}
