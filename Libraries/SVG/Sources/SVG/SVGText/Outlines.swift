/**
 * @file Outlines.swift
 * @brief 管理场景字体资源聚合、路径仿射映射以及文本字形轮廓与位图墨迹提取。
 */

import GraphicsCore

/**
 * @brief 汇总单个 SVG 场景内所有文本绘制对象所引用字体资源的复合 `FontResources` 容器。
 */
struct SceneFonts: FontResources {
    /// @brief 字体标识符到其原始 `FontResources` 持有者的映射表。
    private var owners: [FontID: any FontResources] = [:]
    /// @brief 当前场景字体集合所属的字体作用域标识；尚未登记字体时为 `nil`。
    var scope: SIMD2<UInt64>? { owners.keys.first?.scope }
    /// @brief 当前场景已登记的所有字体标识符集合。
    var fonts: Set<FontID> { Set(owners.keys) }

    /**
     * @brief 将文本绘制对象中的全部字形串所用字体登记并保留到当前场景字体集合中。
     *
     * @param blob 待登记的文本绘制对象。
     * @throws FontError 当文本绘制对象中的字体作用域与现有场景作用域不一致时抛出 `FontError.wrongScope`。
     */
    mutating func retain(_ blob: TextBlob) throws {
        for run in blob.runs {
            guard scope == nil || run.font.scope == scope else { throw FontError.wrongScope }
            owners[run.font] = blob.fonts
        }
    }

    /**
     * @brief 查找指定字体标识符对应的底层 `FontResources` 持有者。
     *
     * @param font 目标字体标识符。
     * @return 持有该字体的资源集合。
     * @throws FontError 当字体未在场景中登记时抛出 `FontError.invalidResource`。
     */
    private func owner(_ font: FontID) throws -> any FontResources {
        guard let owner = owners[font] else { throw FontError.invalidResource }
        return owner
    }

    /**
     * @brief 获取指定字体标识符对应的字面度量与描述信息。
     *
     * @param id 目标字体标识符。
     * @return 对应的 `FontFace` 实例。
     * @throws FontError 当字体未登记或底层查询失败时抛出。
     */
    func face(_ id: FontID) throws -> FontFace { try owner(id).face(id) }

    /**
     * @brief 获取指定字体中某个字形的矢量轮廓路径。
     *
     * @param glyph 目标字形标识符。
     * @param font 字形所属字体标识符。
     * @return 字形的归一化 em 空间矢量路径；若为彩色或位图字形则返回 `nil`。
     * @throws FontError 当字体未登记或轮廓查询失败时抛出。
     */
    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]? {
        try owner(font).outline(glyph, in: font)
    }

    /**
     * @brief 按给定像素每 em 比例栅格化指定字体中的单个字形位图。
     *
     * @param glyph 目标字形标识符。
     * @param font 字形所属字体标识符。
     * @param pixelsPerEm 目标渲染分辨率（每 em 对应的像素数）。
     * @return 栅格化后的字形图像数据。
     * @throws FontError 当字体未登记或位图渲染失败时抛出。
     */
    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        try owner(font).bitmap(glyph, in: font, pixelsPerEm: pixelsPerEm)
    }
}

extension PathElement2D {
    /**
     * @brief 使用给定二维仿射变换映射当前路径元素的全部控制点与端点。
     *
     * @param t 应用于路径坐标的二维仿射变换矩阵。
     * @return 变换后的路径元素。
     */
    func mapped(_ t: Affine2D) -> Self {
        switch self {
        case .move(let p): return .move(t.map(p))
        case .line(let p): return .line(t.map(p))
        case .quad(let a, let b): return .quad(t.map(a), t.map(b))
        case .cubic(let a, let b, let c): return .cubic(t.map(a), t.map(b), t.map(c))
        case .close: return .close
        }
    }
}

extension SceneBuilder {
    /**
     * @brief 提取文本绘制对象中所有字形在用户空间中的组合轮廓路径（用于命中测试、包围盒或裁剪路径）。
     *
     * @param blob 已定位的文本绘制对象。
     * @return 用户空间测量路径及可选的非缩放描边路径，后者排除位图字形的占位矩形。非缩放描边、拉伸或图案绘制时记录矢量字形的路径结束下标。
     * @throws SVGError 当访问配额、像素预算或路径段数超出限制时抛出。
     */
    func outlines(_ blob: TextBlob, vectorOnly: Bool, fixed: Bool, patterned: Bool) throws
        -> (path: [PathElement2D], vectors: [PathElement2D]?, glyphEnds: [Int]) {
        var glyphEnds: [Int] = []
        var hasBitmap = false
        var vectors: [PathElement2D]?
        var path: [PathElement2D] = []
        for run in blob.runs {
            let scale = Affine2D(scaleX: run.fontSize, y: run.fontSize)
            for glyph in run.glyphs {
                try gradients.charge()
                let position = Affine2D(translationX: glyph.position.x, y: glyph.position.y)
                let local = try Geometry64.compose(glyph.transform ?? .identity, scale)
                let t = try Geometry64.compose(run.runToUser, Geometry64.compose(position, local))
                let outline: [PathElement2D]
                let outlineIsVector: Bool
                if let vector = try blob.fonts.outline(glyph.id, in: run.font) {
                    outlineIsVector = true
                    outline = vector
                } else {
                    outlineIsVector = false
                    hasBitmap = true
                    if fixed && vectors == nil { vectors = path }
                    guard !vectorOnly else { throw SVGError.unsupported("stretch bitmap glyph") }
                    // Color glyphs remain glyph commands. Never use their bounding
                    // rectangle as clip ink.
                    guard remainingPixels > 0 else { throw SVGError.limitExceeded }
                    let image = try blob.fonts.bitmap(glyph.id, in: run.font, pixelsPerEm: min(128, run.fontSize))
                    guard image.width <= remainingPixels / image.height else { throw SVGError.limitExceeded }
                    remainingPixels -= image.width * image.height
                    outline = try output.clipping ? image.ink(limit: segments) : image.emBounds.outline
                }
                guard outline.count <= segments else { throw SVGError.limitExceeded }
                segments -= outline.count
                let start = path.count
                path.append(contentsOf: outline.map { $0.mapped(t) })
                if vectors != nil, outlineIsVector { vectors?.append(contentsOf: path[start...]) }
                if fixed || vectorOnly || patterned { glyphEnds.append(vectors?.count ?? path.count) }
            }
        }
        // A bitmap contributes a measurement box, never a vector fill.
        // Fixed strokes still need their indices into the vector-only path.
        return (path, vectors, hasBitmap && !fixed ? [] : glyphEnds)
    }
}

private extension GlyphImage {
    /**
     * @brief 将彩色或位图字形中连续的非透明像素逐行转换为 em 空间矩形轮廓路径。
     *
     * @param limit 允许生成的最大路径元素总数上限。
     * @return 覆盖所有非透明像素墨迹区域的矩形路径元素列表。
     * @throws SVGError 当生成的路径元素数量超过 `limit` 时抛出 `SVGError.limitExceeded`。
     * @note 仅在构建 `clipPath` 裁剪路径时使用；常规文本回放保留原始彩色字形渲染。
     */
    func ink(limit: Int) throws -> [PathElement2D] {
        let stride = format == .alpha8 ? 1 : 4
        let dx = emBounds.size.width / Double(width)
        let dy = emBounds.size.height / Double(height)
        var result: [PathElement2D] = []
        for row in 0..<height {
            try Task.checkCancellation()
            func visible(_ x: Int) -> Bool { bytes[(row * width + x + 1) * stride - 1] > 0 }
            var x = 0
            while x < width {
                if !visible(x) { x += 1; continue }
                let first = x
                while x < width && visible(x) { x += 1 }
                guard result.count <= limit - 5 else { throw SVGError.limitExceeded }
                let origin = emBounds.origin + Point2D(Double(first) * dx, Double(row) * dy)
                let size = Size2D(width: Double(x - first) * dx, height: dy)
                result += Rect2D(origin: origin, size: size).outline
            }
        }
        return result
    }
}
