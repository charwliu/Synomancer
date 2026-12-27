/**
 * @file EBookFixedPage.swift
 * @brief 实现固定版面电子书页面与内嵌 SVG 的解析、排版、图层合成、绘制、命中测试及无障碍内容提取。
 */

import PublicationCore
import SVG
import EBookStyles
#if !EBOOK_HB_ONLY
import CoreText
#else
import CoreGraphics
#endif
import GraphicsCoreHB
import GraphicsCoreCG
import Foundation

/**
 * @brief 固定版面电子书单页的排版与渲染模型。
 *
 * 将固定版面 XHTML 页面或独立/内嵌 SVG 文档解析为有序绘制图层列表，
 * 支持 CSS 盒模型、Flex/Grid/表格布局、SVG 矢量图形与文本、蒙版/裁剪/滤镜合成、
 * 指针命中测试以及无障碍语义提取。
 *
 * @note 在真正绘制到图形上下文之前，所有几何坐标均采用出版物的左上角原点坐标系。
 */
public struct EBookFixedPage {
    /// @brief 可在 SVG 子树中向下继承的样式属性名集合。
    private static let svgInheritedStyles = Set(["fill", "stroke", "stroke-width", "fill-rule", "color",
        "fill-opacity", "stroke-opacity", "stroke-linecap", "stroke-linejoin", "stroke-miterlimit",
        "stroke-dasharray", "stroke-dashoffset", "paint-order", "shape-rendering", "image-rendering", "pointer-events", "visibility",
        "text-anchor", "text-align", "direction", "dominant-baseline"])
        .union(EBookSVGMarkers.properties)
    /// @brief SVG 混合与隔离相关的合成属性名列表。
    private static let svgCompositingProperties = ["mix-blend-mode", "isolation"]
    /// @brief 替换元素对象适配与定位相关的属性名列表。
    private static let objectPlacementProperties = ["object-fit", "object-position"]
    /// @brief 在 SVG 节点遍历中随继承上下文向子元素传递的完整样式键集合。
    private static let svgCarriedStyles = svgInheritedStyles.union(["vector-effect"] + svgCompositingProperties + objectPlacementProperties)
    /// @brief SVG 文本定位坐标属性名列表（`x`、`y`、`dx`、`dy`）。
    private static let svgCoordinates = ["x", "y", "dx", "dy"]
    /// @brief 受支持的基础 SVG 矢量形状元素名称集合。
    static let svgShapeNames: Set<String> = ["rect", "circle", "ellipse", "line", "polygon", "polyline", "path"]

    /**
     * @brief SVG `pointer-events` 属性的解析值，用于决定元素在何种可见性与绘制状态下参与命中测试。
     */
    enum SVGPointerEvents: String {
        /// @brief 默认模式，等价于 `visiblePainted`。
        case auto
        /// @brief 不响应任何指针事件。
        case none
        /// @brief 按元素边界框响应指针事件。
        case boundingBox = "bounding-box"
        /// @brief 仅当元素可见且填充或描边有实际绘制时响应。
        case visiblePainted = "visiblepainted"
        /// @brief 仅当元素可见且命中填充区域时响应。
        case visibleFill = "visiblefill"
        /// @brief 仅当元素可见且命中描边区域时响应。
        case visibleStroke = "visiblestroke"
        /// @brief 只要元素可见即对填充和描边区域响应。
        case visible
        /// @brief 无论可见性如何，只要填充或描边有实际绘制即响应。
        case painted
        /// @brief 无论可见性与绘制与否，命中填充区域即响应。
        case fill
        /// @brief 无论可见性与绘制与否，命中描边区域即响应。
        case stroke
        /// @brief 无论可见性与绘制与否，命中填充或描边区域即响应。
        case all

        /**
         * @brief 将属性字符串解析为 `SVGPointerEvents`，未指定或无法识别时回退到继承值。
         *
         * @param value 属性原始字符串。
         * @param inherited 父级继承的指针事件模式，默认为 `.auto`。
         * @return 解析后的指针事件模式。
         */
        static func resolve(_ value: String?, inheriting inherited: Self = .auto) -> Self {
            if value?.lowercased() == "initial" { return .auto }
            return value.flatMap { Self(rawValue: $0.lowercased()) } ?? inherited
        }

        /// @brief 是否要求对应区域具有实际绘制颜料才允许命中。
        var requiresPaint: Bool { self == .auto || self == .visiblePainted || self == .painted }
        /// @brief 命中测试是否包含填充区域。
        var includesFill: Bool { self != .stroke && self != .visibleStroke }
        /// @brief 命中测试是否包含描边区域。
        var includesStroke: Bool { self != .fill && self != .visibleFill }

        /**
         * @brief 判断在给定可见性与绘制状态下当前模式是否允许响应指针事件。
         *
         * @param visible 元素当前是否可见。
         * @param painted 元素是否具有实际绘制内容，默认为 `true`。
         * @return 允许命中时返回 `true`。
         */
        func admits(visible: Bool, painted: Bool = true) -> Bool {
            switch self {
            case .none: false
            case .auto, .visiblePainted: visible && painted
            case .visibleFill, .visibleStroke, .visible: visible
            case .painted: painted
            default: true
            }
        }
    }

    /**
     * @brief 解析 SVG/CSS `visibility` 属性值，未指定或未知时沿用继承可见性。
     *
     * @param value 属性原始字符串。
     * @param inherited 父级继承的可见性状态，默认为 `true`。
     * @return 元素可见返回 `true`，隐藏或折叠返回 `false`。
     */
    static func svgVisibility(_ value: String?, inheriting inherited: Bool = true) -> Bool {
        switch value?.lowercased() {
        case "visible", "initial": true
        case "hidden", "collapse": false
        default: inherited
        }
    }

    /**
     * @brief 图层用于指针命中测试的几何区域描述。
     */
    fileprivate enum PointerRegion {
        /// @brief 明确排除指针命中测试。
        case excluded
        /// @brief 直接委托图层内容本身的几何形状判断命中。
        case content
        /// @brief 使用显式的填充路径、填充规则与可选描边路径进行命中检测。
        case paths(fill: CGPath?, rule: CGPathFillRule, stroke: CGPath? = nil)
    }

    /**
     * @brief 固定版面图层可承载的具体可视化内容类型。
     */
    enum Content {
        /// @brief 常规矩形区域内的块级正文文本及其书写模式。
        case text(Range<Int>, CGRect, EBookWritingMode)
        /// @brief 包含内联原子对象占位符的行内排版文本行序列。
        case inlineText([EBookLayout.Line], CGRect)
        /// @brief 独立定位的 SVG 文本簇（支持路径变形、字形填充与描边）。
        case positionedText(PositionedText)
        /// @brief 作为图形呈现（例如 `<use>` 实例或省略号标记）的定位文本及其单元格路径。
        case graphicText(PositionedText, cell: CGPath)
        /// @brief 轴对齐矩形内的普通位图/矢量图像引用。
        case image(EBookReference, CGRect)
        /// @brief 带仿射变换、局部裁切与采样策略的 SVG/定位图像。
        case positionedImage(PositionedImage)
        /// @brief 图像缺失时用于替代显示的 `alt`/无障碍文本回退内容。
        case imageAlternative(ImageAlternative)
        /// @brief 纯色矩形填充。
        case fill(CGColor, CGRect)
        /// @brief CSS 背景图像或渐变平铺绘制数据。
        case background(EBookCSSBackground.Paint)
        /// @brief CSS 盒阴影（外阴影或内阴影）绘制数据。
        case boxShadow(EBookBoxShadow)
        /// @brief SVG 矢量图形（含填充、描边及标记图层）。
        case vector(Vector)
        /// @brief 拥有独立局部坐标系和嵌套图层树的嵌入子树（如变换盒或 `foreignObject`）。
        case embedded(Embedded)

        /**
         * @brief 判断给定局部坐标点是否命中当前图层内容。
         *
         * @param point 图层所在坐标系中的测试点。
         * @return 点落在内容可命中几何内时返回 `true`。
         */
        func contains(_ point: CGPoint) -> Bool {
            switch self {
            case .text, .inlineText, .positionedText, .fill, .boxShadow, .embedded: return false
            case .graphicText(_, let cell): return cell.contains(point)
            case .image(_, let rect): return rect.contains(point)
            case .positionedImage(let image):
                let local = point.applying(image.transform.inverted())
                return image.rect.contains(local) && image.clip?.contains(local) != false
            case .imageAlternative(let alternative):
                return CGRect(origin: .zero, size: alternative.size).contains(point.applying(alternative.transform.inverted()))
            case .background(let background):
                return background.source.reference != nil && background.tiles.contains(point)
            case .vector(let vector):
                return vector.fill?.path.contains(point, using: vector.fillRule) == true
                    || vector.stroke?.path.contains(point) == true
            }
        }
    }

    /**
     * @brief SVG 矢量图形的完整绘制描述，包含填充、描边、绘制顺序与路径标记。
     */
    struct Vector {
        /**
         * @brief SVG `paint-order` 支持的三个绘制阶段。
         */
        enum PaintOperation: String, CaseIterable {
            /// @brief 绘制图形填充。
            case fill
            /// @brief 绘制图形描边。
            case stroke
            /// @brief 绘制顶点与端点标记（marker）。
            case markers

            /**
             * @brief 解析 CSS/SVG `paint-order` 属性值为完整的绘制操作序列。
             *
             * @param value 属性原始字符串。
             * @return 合法时返回补全剩余默认阶段后的三元操作顺序；语法无效时返回 `nil`。
             */
            static func order(_ value: String) -> [Self]? {
                if value == "normal" { return allCases }
                let words = value.split(whereSeparator: \.isWhitespace)
                let specified = words.compactMap { Self(rawValue: String($0)) }
                guard !specified.isEmpty, words.count == specified.count, Set(specified).count == specified.count else { return nil }
                return specified + allCases.filter { !specified.contains($0) }
            }
        }

        /**
         * @brief 单一路径及其对应颜料源的绘制单元。
         */
        struct Paint {
            /**
             * @brief 矢量路径可使用的颜料来源类型。
             */
            enum Source {
                /// @brief 空绘制（不可见或零透明度，无需渲染）。
                case empty
                /// @brief 纯色填充。
                case color(CGColor)
                /// @brief Core Graphics 渐变着色器及其变换矩阵。
                case shading(CGShading, CGAffineTransform)
                /// @brief SVG `<pattern>` 图案平铺绘制器。
                case pattern(EBookSVGPatterns.Paint)
                /// @brief 焦点与外圆相切的径向渐变专用绘制器。
                case tangentRadial(EBookSVGGradients.TangentRadial)
            }

            /// @brief 待填充或裁切的目标几何路径。
            let path: CGPath
            /// @brief 路径使用的颜料来源。
            let source: Source
            /// @brief 可选的边缘抗锯齿开关（对应 `shape-rendering`）；`nil` 表示沿用上下文设置。
            var antialiasesEdges: Bool? = nil

            /**
             * @brief 使用指定填充规则在图形上下文中绘制当前路径颜料。
             *
             * @param context 目标 Core Graphics 绘制上下文。
             * @param rule 路径填充或裁切规则（winding 或 even-odd）。
             * @param pixelLimit 可选的离屏像素预算上限（用于图案和渐变采样）。
             * @param drawImage 绘制嵌套图像资源的回调闭包。
             */
            func draw(in context: CGContext, using rule: CGPathFillRule, pixelLimit: Int?,
                      drawImage: EBookFixedPage.DrawImage?) {
                if let antialiasesEdges {
                    context.saveGState()
                    context.setShouldAntialias(antialiasesEdges)
                }
                defer {
                    if antialiasesEdges != nil { context.restoreGState() }
                }
                switch source {
                case .empty: break
                case .color(let color):
                    context.setFillColor(color)
                    context.addPath(path)
                    context.fillPath(using: rule)
                case .shading(let shading, let transform):
                    context.saveGState()
                    context.addPath(path)
                    context.clip(using: rule)
                    context.concatenate(transform)
                    context.drawShading(shading)
                    context.restoreGState()
                case .pattern(let paint):
                    context.saveGState()
                    context.addPath(path)
                    context.clip(using: rule)
                    paint.draw(in: context, pixelLimit: pixelLimit, drawImage: drawImage)
                    context.restoreGState()
                case .tangentRadial(let paint):
                    context.saveGState()
                    context.addPath(path)
                    context.clip(using: rule)
                    paint.draw(in: context, pixelLimit: pixelLimit)
                    context.restoreGState()
                }
            }
        }

        /// @brief 图形填充绘制单元；无填充时为 `nil`。
        let fill: Paint?
        /// @brief 图形描边绘制单元；无描边时为 `nil`。
        let stroke: Paint?
        /// @brief 填充阶段使用的路径规则。
        let fillRule: CGPathFillRule
        /// @brief `fill`、`stroke` 与 `markers` 的绘制先后顺序。
        let order: [PaintOperation]
        /// @brief 附着在路径顶点上的标记（marker）图层集合。
        var markers: [Layer] = []
        /// @brief 所有标记图层的合并边界矩形。
        var markerBounds: CGRect = .null

        /// @brief 填充与描边路径的联合外包矩形（不含标记）。
        var bounds: CGRect {
            (fill?.path.boundingBoxOfPath ?? .null).union(stroke?.path.boundingBoxOfPath ?? .null)
        }

        /**
         * @brief 按 `order` 顺序将矢量图形的填充、描边与标记绘制到图形上下文中。
         *
         * @param context 目标绘制上下文。
         * @param scale 当前绘制缩放倍率。
         * @param pixelLimit 可选的离屏位图像素上限。
         * @param drawImage 图像资源绘制回调。
         */
        func draw(in context: CGContext, scale: CGFloat, pixelLimit: Int?,
                  drawImage: EBookFixedPage.DrawImage?) {
            for operation in order {
                switch operation {
                case .fill: fill?.draw(in: context, using: fillRule, pixelLimit: pixelLimit, drawImage: drawImage)
                case .stroke: stroke?.draw(in: context, using: .winding, pixelLimit: pixelLimit, drawImage: drawImage)
                case .markers:
                    if !markers.isEmpty {
                        EBookFixedPage.drawLayers(markers, in: context, scale: scale, maskPixels: pixelLimit, drawImage: drawImage)
                    }
                }
            }
        }
    }

    /**
     * @brief 位图字体字形轮廓追踪与缓存器。
     *
     * 仅含位图的字体（如部分彩色 Emoji 或位图字体）无法通过 Core Text 直接提供矢量轮廓，
     * 本类通过将字形光栅化到临时位图并按透明度阈值合并扫描线矩形来近似提取其裁剪路径。
     */
    final class BitmapGlyphClips {
        /**
         * @brief 以字体实例与字形编号组成的缓存键。
         */
        #if !EBOOK_HB_ONLY
        private struct Key: Hashable {
            /// @brief 字形所属的 Core Text 字体。
            let font: CTFont
            /// @brief 字体内的字形索引。
            let glyph: CGGlyph

            /**
             * @brief 判断两个字形缓存键是否指向同一字体及字形。
             *
             * @param lhs 左侧缓存键。
             * @param rhs 右侧缓存键。
             * @return 字体与字形均一致时返回 `true`。
             */
            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.glyph == rhs.glyph && CFEqual(lhs.font, rhs.font)
            }

            /**
             * @brief 将字形编号与字体哈希写入哈希计算器。
             *
             * @param hasher 目标哈希计算器。
             */
            func hash(into hasher: inout Hasher) {
                hasher.combine(glyph)
                hasher.combine(CFHash(font))
            }
        }

        /// @brief 已追踪字形轮廓的路径缓存（空路径表示字形无有效覆盖区域）。
        private var paths: [Key: CGPath] = [:]

        /**
         * @brief 获取指定字体中单个位图字形的近似轮廓路径，命中缓存时直接返回。
         *
         * @param character 目标字形编号。
         * @param font 字形所属的 `CTFont`。
         * @return 追踪得到的字形轮廓路径；无法提取或字形为空白时返回 `nil`。
         * @throws 若当前任务已被取消则抛出取消错误。
         */
        func outline(for character: CGGlyph, in font: CTFont) throws -> CGPath? {
            let key = Key(font: font, glyph: character)
            if let cached = paths[key] { return cached.isEmpty ? nil : cached }
            let path = try Self.trace(character, in: font)
            if paths.count < 128 { paths[key] = path ?? CGMutablePath() }
            return path
        }

        /**
         * @brief 将单个位图字形绘制到临时 RGBA 缓冲区并追踪出合并后的矩形轮廓路径。
         *
         * @param character 目标字形编号。
         * @param font 字形所属的 `CTFont`。
         * @return 字形空间下的轮廓 `CGPath`；字形不可见或尺寸非法时返回 `nil`。
         * @throws 若当前任务已被取消则抛出取消错误。
         */
        private static func trace(_ character: CGGlyph, in font: CTFont) throws -> CGPath? {
            var glyph = character
            let bounds = CTFontGetBoundingRectsForGlyphs(font, .default, &glyph, nil, 1)
            guard !bounds.isEmpty, !bounds.isInfinite else { return nil }
            let longestSide = max(bounds.width, bounds.height)
            // Sample in glyph space so a normalized objectBoundingBox glyph has the same detail.
            let scale = min(256, max(128, longestSide * 3)) / longestSide
            let left = floor(bounds.minX * scale) - 1
            let right = ceil(bounds.maxX * scale) + 1
            let bottom = floor(bounds.minY * scale) - 1
            let top = ceil(bounds.maxY * scale) + 1
            guard [scale, left, right, bottom, top].allSatisfy(\.isFinite),
                  right > left, right - left <= 260, top > bottom, top - bottom <= 260 else { return nil }
            let width = Int(right - left), height = Int(top - bottom)
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                               | CGBitmapInfo.byteOrder32Big.rawValue),
                  let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            context.translateBy(x: -left, y: -bottom)
            context.scaleBy(x: scale, y: scale)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            var position = CGPoint.zero
            CTFontDrawGlyphs(font, &glyph, &position, 1, context)

            let unit = 1 / scale
            let map = CGAffineTransform(a: unit, b: 0, c: 0, d: -unit, tx: left * unit, ty: top * unit)
            return try traceAlpha(pixels, width: width, height: height, stride: context.bytesPerRow, map: map)
        }
        #endif

        static func traceAlpha(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int,
                               stride: Int, map: CGAffineTransform) throws -> CGPath? {
            var peak: UInt8 = 0
            for row in 0..<height {
                let bytes = pixels.advanced(by: row * stride)
                for column in 0..<width { peak = max(peak, bytes[4 * column + 3]) }
            }
            guard peak > 0 else { return nil }
            // Keep covered interiors of partially transparent artwork while excluding soft edge fringes.
            let threshold = max(1, peak / 4)
            let outline = CGMutablePath()
            var open: [Range<Int>: Int] = [:]
            for row in 0...height {
                if row.isMultiple(of: 32) { try Task.checkCancellation() }
                var continued: [Range<Int>: Int] = [:]
                if row < height {
                    let bytes = pixels.advanced(by: row * stride)
                    var column = 0
                    while column < width {
                        if bytes[4 * column + 3] < threshold {
                            column += 1
                            continue
                        }
                        let start = column
                        repeat { column += 1 } while column < width && bytes[4 * column + 3] >= threshold
                        let span = start..<column
                        continued[span] = open.removeValue(forKey: span) ?? row
                    }
                }
                // Merge identical horizontal runs across rows before converting to a path.
                for (span, start) in open {
                    outline.addRect(CGRect(x: span.lowerBound, y: start, width: span.count, height: row - start))
                }
                open = continued
            }
            guard !outline.isEmpty else { return nil }
            var map = map
            return outline.copy(using: &map)
        }
    }

    /**
     * @brief 具有精确基线坐标与仿射变换的 SVG 定位文本单元。
     *
     * 支持整行或单字素簇（Cluster）渲染、沿曲线变形的字形轮廓（`textPath method="stretch"`）、
     * 渐变/图案填充以及按 `paint-order` 拆分的字形前后描边。
     */
    struct PositionedText {
        /**
         * @brief 指向某个 `CTRun` 内部连续字形索引区间的切片。
         */
        struct RunSlice {
            /// @brief 所属的 Core Text 字形运行段。
            let run: NativeRun
            /// @brief 该切片涵盖的字形索引范围。
            var glyphs: Range<Int>
        }

        /**
         * @brief 竖排或自定义方向下单个字形簇的局部放置变换描述。
         */
        struct GlyphPlacement {
            /// @brief 将 Core Text 字形坐标映射到文本行内联轴与交叉轴坐标的仿射变换。
            let transform: CGAffineTransform
            /// @brief 是否使用字体的原生竖排字形形态（`TextAttribute.verticalForms`）。
            let nativeVertical: Bool
        }

        /**
         * @brief 从 `CTLine` 切分出的单个可独立定位字素簇。
         */
        struct Cluster {
            /// @brief 对应在布局文本中的 UTF-16 字符范围。
            var range: Range<Int>
            /// @brief 簇在行局部坐标系下的排印边界矩形。
            let bounds: CGRect
            /// @brief 组成该簇的一个或多个 `CTRun` 字形切片。
            let runs: [RunSlice]
            var hb: EBookHBText.SVGCell? = nil
            /// @brief 可选的自定义字形放置变换（主要用于竖排文本）。
            var glyphPlacement: GlyphPlacement? = nil
            /// @brief 内联方向步进缩放系数（用于竖排步进校正或 `textLength` 缩放）。
            var advanceScale: CGFloat = 1
            /// @brief 当行经过重新塑形拆分时，用于将局部索引映射回原文本偏移的投影表。
            var projection: EBookLayout.InlineProjection? = nil
        }

        /// @brief 底层 Core Text 文本行对象。
        let line: NativeLine?
        var hb: EBookHBText.SVGCell? { cluster?.hb }
        /// @brief 文本基线在局部坐标系下的起点。
        var baseline: CGPoint
        /// @brief 从文本局部坐标系到页面坐标系的仿射变换。
        let transform: CGAffineTransform
        /// @brief 非 `nil` 时仅绘制该行内的指定字素簇切片。
        var cluster: Cluster? = nil
        /// @brief 沿曲线拉伸变形时的路径映射器；非拉伸文本为 `nil`。
        var warp: TextWarp? = nil
        /// @brief 经 `warp` 变形后的最终字形路径及前景色列表。
        var warpedGlyphs: [(path: CGPath, color: CGColor)] = []
        /// @brief 需要额外以矢量颜料（渐变、图案等）绘制的字形填充集合。
        var glyphFills: [Vector.Paint] = []
        /// @brief 位于字形主体下方绘制的描边集合。
        var strokesBelow: [Vector.Paint] = []
        /// @brief 位于字形主体上方绘制的描边集合。
        var strokesAbove: [Vector.Paint] = []

        /// @brief 当前文本或字素簇在局部坐标系下的排印单元格矩形。
        var cellBounds: CGRect {
            if let cluster { return cluster.bounds }
            #if !EBOOK_HB_ONLY
            guard let line else { return .null }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let advance = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            return CGRect(x: baseline.x, y: baseline.y - ascent, width: advance, height: ascent + descent)
            #else
            return .null
            #endif
        }

        /// @brief 文本单元格的轮廓路径及对应页面变换；启用 `warp` 时返回已变形的页面空间路径与单位矩阵。
        var cellOutline: (CGPath, CGAffineTransform) {
            let cell = CGPath(rect: cellBounds, transform: nil)
            if let warp { return (warp.outline(cell), .identity) }
            return (cell, transform)
        }

        /**
         * @brief 将当前定位文本所有字形的轮廓路径追加到目标可变路径中。
         *
         * @param outline 接收字形轮廓的可变路径。
         * @param bitmapClips 位图字形轮廓追踪缓存器。
         * @throws 若追踪过程检测到任务取消则抛出错误。
         */
        func appendOutline(to outline: CGMutablePath, bitmapClips: BitmapGlyphClips) throws {
            if warp != nil {
                for glyph in warpedGlyphs { outline.addPath(glyph.path) }
                return
            }
            try glyphOutlines(bitmapClips: bitmapClips) { path, _ in outline.addPath(path) }
        }

        /**
         * @brief 遍历符合条件的字形运行段，将其页面空间下的字形轮廓路径交给回调处理。
         *
         * @param include 根据运行段属性过滤是否提取该运行段的谓词，默认全部包含。
         * @param bitmapClips 可选的位图字形轮廓回退追踪器。
         * @param append 接收每个变换后字形路径及其运行段属性的回调闭包。
         * @throws 回调抛出错误或任务被取消时向上传播。
         */
        func glyphOutlines(where include: (NSDictionary) -> Bool = { _ in true },
                           bitmapClips: BitmapGlyphClips? = nil,
                           _ append: (CGPath, NSDictionary) throws -> Void) throws {
            if let hb {
                let attributes = hb.attributes
                guard include(attributes) else { return }
                try EBookHBText.paint(hb.row, at: .zero, cell: hb, geometryOnly: true,
                                      traceBitmap: bitmapClips != nil) { path, _ in
                    var map = hb.axis.concatenating(.init(translationX: baseline.x, y: baseline.y)).concatenating(transform)
                    if let outline = path.copy(using: &map) { try append(outline, attributes) }
                }
                return
            }
            #if !EBOOK_HB_ONLY
            guard let line else { return }
            let slices = cluster?.runs ?? (CTLineGetGlyphRuns(line) as! [CTRun]).map {
                RunSlice(run: $0, glyphs: 0..<CTRunGetGlyphCount($0))
            }
            let placement = cluster?.glyphPlacement
            let pageTransform = (placement?.transform ?? CGAffineTransform(scaleX: 1, y: -1))
                .concatenating(.init(translationX: baseline.x, y: baseline.y)).concatenating(transform)
            for slice in slices where !slice.glyphs.isEmpty {
                let run = slice.run
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard include(attributes), let value = attributes[TextAttribute.font] else { continue }
                let font = value as! CTFont
                let range = CFRange(location: slice.glyphs.lowerBound, length: slice.glyphs.count)
                var glyphs = [CGGlyph](repeating: 0, count: range.length)
                var positions = [CGPoint](repeating: .zero, count: range.length)
                CTRunGetGlyphs(run, range, &glyphs)
                CTRunGetPositions(run, range, &positions)
                let matrix = placement?.nativeVertical == true ? .identity : CTRunGetTextMatrix(run)
                for index in glyphs.indices {
                    if index.isMultiple(of: 256) { try Task.checkCancellation() }
                    let vector = CTFontCreatePathForGlyph(font, glyphs[index], nil)
                    let outline = if let vector, !vector.isEmpty { vector }
                        else { try bitmapClips?.outline(for: glyphs[index], in: font) }
                    guard let outline else { continue }
                    let origin = positions[index]
                    var map = matrix.concatenating(.init(translationX: origin.x, y: origin.y))
                        .concatenating(pageTransform)
                    if let path = outline.copy(using: &map) { try append(path, attributes) }
                }
            }
            #endif
        }

        // Reuse the native SVG placement, including the cluster slice and glyph orientation.
        func appendArtwork(to builder: inout EBookPageArtwork.Builder) throws {
            func append(_ paints: [Vector.Paint], to target: inout EBookPageArtwork.Builder) throws {
                for paint in paints {
                    switch paint.source {
                    case .empty: continue
                    case .color(let color):
                        target.commands.append(.fillPath(try EBookPageArtwork.Builder.ink(color), try GraphicsCG.path(paint.path)))
                    default: throw EBookPageArtwork.ArtworkError.unsupported
                    }
                }
            }
            try append(strokesBelow + glyphFills, to: &builder)
            if warp != nil {
                for glyph in warpedGlyphs {
                    builder.commands.append(.fillPath(try EBookPageArtwork.Builder.ink(glyph.color), try GraphicsCG.path(glyph.path)))
                }
            } else if let hb {
                var map = hb.axis.concatenating(.init(translationX: baseline.x, y: baseline.y)).concatenating(transform)
                try EBookHBText.paint(hb.row, at: .zero, cell: hb) { path, ink in
                    guard let path = path.copy(using: &map) else { throw EBookPageArtwork.ArtworkError.unsupported }
                    builder.commands.append(.fillPath(ink, try GraphicsCG.path(path)))
                }
            } else {
                // Bitmap glyphs cannot be detected after glyphOutlines has skipped them.
                #if !EBOOK_HB_ONLY
                if let line {
                    for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                        let attributes = CTRunGetAttributes(run) as NSDictionary
                        guard let font = attributes[TextAttribute.font], CFGetTypeID(font as CFTypeRef) == CTFontGetTypeID(),
                              !CTFontGetSymbolicTraits(font as! CTFont).contains(.traitColorGlyphs)
                        else { throw EBookPageArtwork.ArtworkError.unsupported }
                    }
                }
                #endif
                try glyphOutlines { path, attributes in
                    let ink: CGColor
                    if let value = attributes[TextAttribute.foregroundColor], CFGetTypeID(value as CFTypeRef) == CGColor.typeID {
                        ink = value as! CGColor
                    } else { ink = CGColor(gray: 0, alpha: 1) }
                    builder.commands.append(.fillPath(try EBookPageArtwork.Builder.ink(ink), try GraphicsCG.path(path)))
                }
            }
            try append(strokesAbove, to: &builder)
        }

        /**
         * @brief 将定位文本（依次为下层描边、自定义填充、正文或变形字形、上层描边）绘制到图形上下文。
         *
         * @param context 目标 Core Graphics 绘制上下文。
         * @param pixelLimit 可选的离屏像素预算上限。
         * @param drawImage 图案填充中绘制嵌套图像的回调。
         */
        func draw(in context: CGContext, pixelLimit: Int?,
                  drawImage: EBookFixedPage.DrawImage?) {
            for paint in strokesBelow + glyphFills {
                paint.draw(in: context, using: .winding, pixelLimit: pixelLimit, drawImage: drawImage)
            }
            if let warp {
                // Keep each searchable cluster and its painted contour in one PDF span.
                let tagged = hb != nil && context.width == 0
                if tagged { CGPDFContextBeginTag(context, .span, [:] as CFDictionary) }
                defer { if tagged { CGPDFContextEndTag(context) } }
                if let hb, tagged {
                    let map = hb.axis.concatenating(warp.textTransform(for: cellBounds))
                    EBookHBText.recordText(hb.row.blob, run: hb.runIndex, glyphRange: hb.glyphRange,
                                           at: .zero, transform: map, in: context)
                }
                for glyph in warpedGlyphs {
                    context.setFillColor(glyph.color)
                    context.addPath(glyph.path)
                    context.fillPath()
                }
            } else {
                context.saveGState()
                context.concatenate(transform)
                context.translateBy(x: baseline.x, y: baseline.y)
                if let hb {
                    context.concatenate(hb.axis)
                    EBookHBText.draw(hb.row, at: .zero, in: context, cell: hb)
                } else if let cluster, let placement = cluster.glyphPlacement {
                    #if !EBOOK_HB_ONLY
                    drawGlyphs(cluster, with: placement, in: context)
                    #endif
                } else {
                    #if !EBOOK_HB_ONLY
                    context.scaleBy(x: 1, y: -1)
                    context.textMatrix = .identity
                    if let cluster {
                        for slice in cluster.runs {
                            context.textPosition = .zero
                            CTRunDraw(slice.run, context, CFRange(location: slice.glyphs.lowerBound, length: slice.glyphs.count))
                        }
                    } else {
                        context.textPosition = .zero
                        if let line { CTLineDraw(line, context) }
                    }
                    #endif
                }
                context.restoreGState()
            }
            for paint in strokesAbove {
                paint.draw(in: context, using: .winding, pixelLimit: pixelLimit, drawImage: drawImage)
            }
        }

        /**
         * @brief 使用自定义放置变换直接绘制单个字素簇的字形及其下划线。
         *
         * @param cluster 待绘制的字素簇。
         * @param placement 簇对应的局部放置变换与竖排标记。
         * @param context 目标绘制上下文。
         */
        #if !EBOOK_HB_ONLY
        private func drawGlyphs(_ cluster: Cluster, with placement: GlyphPlacement, in context: CGContext) {
            for slice in cluster.runs where !slice.glyphs.isEmpty {
                let attributes = CTRunGetAttributes(slice.run) as NSDictionary
                guard let font = attributes[TextAttribute.font] else { continue }
                let value = attributes[TextAttribute.foregroundColor] as AnyObject?
                let color = value.flatMap { CFGetTypeID($0) == CGColor.typeID ? ($0 as! CGColor) : nil }
                    ?? CGColor(gray: 0, alpha: 1)
                let range = CFRange(location: slice.glyphs.lowerBound, length: slice.glyphs.count)
                var glyphs = [CGGlyph](repeating: 0, count: range.length)
                var positions = [CGPoint](repeating: .zero, count: range.length)
                CTRunGetGlyphs(slice.run, range, &glyphs)
                CTRunGetPositions(slice.run, range, &positions)
                context.saveGState()
                context.concatenate(placement.transform)
                context.setFillColor(color)
                context.textMatrix = placement.nativeVertical ? .identity : CTRunGetTextMatrix(slice.run)
                CTFontDrawGlyphs(font as! CTFont, &glyphs, &positions, range.length, context)
                context.restoreGState()
                if (attributes[TextAttribute.underlineStyle] as? Int ?? 0) != 0 {
                    let width = max(1, CTFontGetUnderlineThickness(font as! CTFont))
                    context.setFillColor(color)
                    context.fill(CGRect(x: cluster.bounds.minX, y: cluster.bounds.maxY - width,
                                        width: cluster.bounds.width, height: width))
                }
            }
        }
        #endif
    }

    /**
     * @brief 带有仿射变换、局部裁切与采样模式的定位图像描述。
     */
    struct PositionedImage {
        /// @brief 目标图像资源的出版物引用。
        let reference: EBookReference
        /// @brief 图像在局部坐标系下的目标绘制矩形。
        let rect: CGRect
        /// @brief 从图像局部坐标系到页面坐标系的仿射变换。
        let transform: CGAffineTransform
        /// @brief 可选的局部视口裁切矩形。
        let clip: CGRect?
        /// @brief 图像缩放重采样策略（对应 `image-rendering`）。
        let sampling: EBookImageSampling
    }

    /**
     * @brief 图像加载失败或缺失时呈现的替代文本帧描述。
     */
    struct ImageAlternative {
        /// @brief 排版好的 Core Text 替代文本帧。
        let frame: NativeFrame?
        var rows: [HBLine] = []
        /// @brief 文本帧对应的局部布局尺寸。
        let size: CGSize
        /// @brief 将替代文本帧映射到页面坐标系的仿射变换。
        let transform: CGAffineTransform
    }

    /**
     * @brief 用于辅助功能（VoiceOver 等）朗读与聚焦的图形语义描述。
     */
    struct AccessibilityGraphic {
        /// @brief 图形元素在章节 DOM 树中的索引路径。
        let path: [Int]
        /// @brief 图形元素对应的源文本 UTF-16 范围。
        let source: Range<Int>
        /// @brief 归一化后的无障碍朗读标签（整合 `aria-label`、`alt`、`title`/`desc` 等）。
        let label: String
        /// @brief 图形在页面坐标系下的可见联合边界矩形。
        let bounds: CGRect
        /// @brief 关联的超链接目标；无链接时为 `nil`。
        let link: EBookChapter.Link?
    }

    /**
     * @brief 按源文本偏移排序的无障碍内容切分项（代表可朗读图形或需跳过的隐藏文本区间）。
     */
    private struct AccessibilitySourceItem {
        /// @brief 源文本中的占用或排除范围。
        let source: Range<Int>
        /// @brief 对应的无障碍图形描述；若仅用于排除隐藏文本则为 `nil`。
        let graphic: AccessibilityGraphic?
    }

    /**
     * @brief 拥有独立局部变换与子图层列表的嵌入绘制容器（如 CSS 变换盒或 SVG `foreignObject`）。
     */
    struct Embedded {
        /// @brief 从子图层局部空间到父空间的仿射变换。
        let transform: CGAffineTransform
        /// @brief 子图层在局部空间内的联合绘制边界。
        let bounds: CGRect
        /// @brief 子图层中的文本是否允许用户选择与检索。
        let selectable: Bool
        /// @brief 嵌入容器内部包含的子图层序列。
        var layers: [Layer]
    }

    /**
     * @brief 固定版面渲染管线中的单个有序绘制图层，携带内容、裁切、链接与合成组信息。
     */
    struct Layer {
        /**
         * @brief 覆盖一段连续图层的离屏合成组（支持透明度、路径裁切、蒙版、滤镜、混合模式与隔离）。
         */
        struct CompositingGroup {
            /// @brief 合成组整体不透明度（0 到 1）。
            let opacity: CGFloat
            /// @brief 合成组在当前空间下的联合边界矩形。
            let bounds: CGRect
            /// @brief 应用于整个合成组的可选矢量裁切路径。
            var clip: CGPath?
            /// @brief 应用于合成组的可选 SVG/CSS 蒙版。
            let mask: EBookSVGMask?
            /// @brief 应用于合成组的可选 SVG/CSS 滤镜执行计划。
            let filter: EBookSVGFilters.Plan?
            /// @brief 合成组与背景合成使用的混合模式。
            let blendMode: CGBlendMode
            /// @brief 是否必须开启独立的透明度隔离层。
            let isolated: Bool
            /// @brief 该合成组包含的连续图层数量（自起始图层向后计数）。
            let layers: Int
        }

        /// @brief 图层承载的可视化内容。
        var content: Content
        /// @brief 图层的轴对齐矩形裁切区域。
        let clip: CGRect
        /// @brief 关联的超链接目标；不可点击跳转时为 `nil`。
        let link: EBookChapter.Link?
        /// @brief 叠加在矩形裁切之上的精确矢量裁切路径（用于命中测试与几何边界计算）。
        var pathClip: CGPath?
        /// @brief 以当前图层作为首个成员开启的嵌套合成组列表（由外到内排序）。
        private(set) var groupsStarting: [CompositingGroup] = []
        /// @brief 当合成组边界为空或被完全裁切时置为 `true`，以跳过实际绘制。
        private(set) var skipsPainting = false
        /// @brief 用于计算 `objectBoundingBox` 的未裁切局部几何路径及其变换（页面构建完成后会清空释放）。
        fileprivate var objectGeometry: (path: CGPath, transform: CGAffineTransform)?
        /// @brief 需统计图形锚点边界的元素 DOM 路径列表（页面构建完成后会清空释放）。
        fileprivate var anchorPaths: [[Int]] = []
        /// @brief 需聚合无障碍边界框的图形元素 DOM 路径列表（页面构建完成后会清空释放）。
        fileprivate var accessibilityArtworkPaths: [[Int]] = []
        /// @brief 当图层为省略号标记时，记录被省略隐藏的布局文本范围列表。
        fileprivate var elidedText: [Range<Int>] = []
        /// @brief 显式指定的指针命中测试区域；为 `nil` 时按默认内容几何判断。
        fileprivate var pointerRegion: PointerRegion?
        /// @brief 对于 `position: fixed` 图层，记录其固定包含块祖先的 DOM 路径，供溢出裁切判断逃逸。
        fileprivate var fixedContainingPath: [Int]?
        /// @brief 仅在绘制阶段生效的额外路径裁切（用于保留逃逸的固定定位后代）。
        fileprivate var paintClip: CGPath?
        /// @brief 对应 SVG 元素的 `visibility` 是否可见；不可见时跳过绘制但仍可按 `pointer-events` 命中。
        fileprivate(set) var svgVisible = true
        /// @brief 当前图层对应的 SVG 文档与 `<use>` 展开节点溯源信息，用于构建共享场景。
        fileprivate var svgNode: EBookSVGReplay.Origin?
        /// @brief 可直接交由 `EBookSVGReplay` 同步重放的预构建静态 SVG 矢量场景。
        fileprivate var svgArtwork: SVGScene?

        /// @brief 当前图层是否被显式排除在指针命中测试之外。
        fileprivate var excludesPointer: Bool {
            if case .excluded = pointerRegion { return true }
            return false
        }

        /// @brief 当前图层是否遵循绘制顺序（而非纯文本流）参与指针命中测试。
        var usesPaintOrderForHitTesting: Bool { pointerRegion != nil }

        /**
         * @brief 判断指定坐标点是否命中当前图层的指针区域。
         *
         * @param point 图层所在坐标系中的测试点。
         * @return 点命中时返回 `true`。
         */
        fileprivate func pointerContains(_ point: CGPoint) -> Bool {
            switch pointerRegion {
            case .excluded: return false
            case let .paths(fill, rule, stroke):
                return fill?.contains(point, using: rule) == true || stroke?.contains(point) == true
            case .content, nil:
                if case .positionedText(let text) = content {
                    if text.warp != nil { return text.cellOutline.0.contains(point) }
                    return text.cellBounds.contains(point.applying(text.transform.inverted()))
                }
                return content.contains(point)
            }
        }

        /**
         * @brief 将当前图层的矢量裁切路径与给定路径求交。
         *
         * @param path 新增的裁切路径。
         */
        fileprivate mutating func intersectClip(_ path: CGPath) {
            pathClip = pathClip.map { $0.intersection(path) } ?? path
        }

        /**
         * @brief 对一组图层统一施加矢量裁切路径，并在外层包裹对应的裁切合成组。
         *
         * @param layers 待裁切的图层数组。
         * @param path 目标裁切路径。
         */
        fileprivate static func clip(_ layers: inout [Layer], to path: CGPath) {
            for index in layers.indices { layers[index].intersectClip(path) }
            composite(1, clip: path, layers: &layers, in: layers.indices)
        }

        /**
         * @brief 对非逃逸的子图层施加溢出裁切，同时允许固定包含块位于 `ancestor` 之外的 `fixed` 图层不受裁切。
         *
         * @param layers 候选图层数组。
         * @param path 容器的溢出裁切路径。
         * @param ancestor 施加溢出裁切的祖先元素 DOM 路径。
         */
        fileprivate static func clipOverflow(_ layers: inout [Layer], to path: CGPath, ancestor: [Int]) {
            let applies = layers.map { $0.fixedContainingPath?.starts(with: ancestor) ?? true }
            if applies.allSatisfy({ $0 }) { clip(&layers, to: path); return }
            guard applies.contains(true) else { return }
            var totals = [0]
            for shouldClip in applies { totals.append(totals.last! + (shouldClip ? 1 : 0)) }

            // Keep mixed compositing groups intact. Clip fully affected groups after compositing
            // and visit their children only when a fixed descendant escapes this overflow.
            func apply(_ range: Range<Int>, skipping firstGroups: Int = 0) {
                var index = range.lowerBound
                while index < range.upperBound {
                    let groupIndex = index == range.lowerBound ? firstGroups : 0
                    if !layers[index].groupsStarting.indices.contains(groupIndex) {
                        if applies[index] {
                            layers[index].paintClip = layers[index].paintClip.map { $0.intersection(path) } ?? path
                        }
                        index += 1
                        continue
                    }
                    let end = index + layers[index].groupsStarting[groupIndex].layers
                    let count = totals[end] - totals[index]
                    if count == end - index {
                        let existing = layers[index].groupsStarting[groupIndex].clip
                        layers[index].groupsStarting[groupIndex].clip = existing.map { $0.intersection(path) } ?? path
                    } else if count != 0 {
                        apply(index..<end, skipping: groupIndex + 1)
                    }
                    index = end
                }
            }
            apply(layers.indices)
            for index in layers.indices where applies[index] { layers[index].intersectClip(path) }
        }

        /**
         * @brief 为指定区间内的连续图层创建一个外围合成组，负责透明度、裁切、蒙版、滤镜与混合模式。
         *
         * 当合成结果的可见边界为空（如不透明度为 0 或与蒙版不相交）时，将区间内所有图层标记为跳过绘制。
         *
         * @param opacity 合成组不透明度。
         * @param clip 可选的矢量裁切路径。
         * @param mask 可选的蒙版对象。
         * @param filter 可选的滤镜执行计划。
         * @param blendMode 混合模式，默认为 `.normal`。
         * @param isolate 是否强制开启隔离透明度层，默认为 `false`。
         * @param layers 目标图层数组。
         * @param range 受该合成组包裹的图层索引区间。
         */
        fileprivate static func composite(_ opacity: CGFloat, clip: CGPath? = nil, mask: EBookSVGMask? = nil,
                                          filter: EBookSVGFilters.Plan? = nil,
                                          blendMode: CGBlendMode = .normal, isolate: Bool = false,
                                          layers: inout [Layer], in range: Range<Int>) {
            let isolated = isolate || opacity < 1 || mask != nil || filter != nil || blendMode != .normal
            guard !range.isEmpty, isolated || clip != nil else { return }
            var bounds = CGRect.null
            if opacity > 0 {
                bounds = filter?.bounds ?? layers[range].reduce(CGRect.null) { $0.union($1.paintBounds) }
            }
            if let mask { bounds = bounds.intersection(mask.bounds) }
            if bounds.isEmpty {
                for index in range {
                    layers[index].skipsPainting = true
                    layers[index].groupsStarting.removeAll()
                }
                return
            }
            // An enclosing SVG element starts before, and ends after, the groups already on these layers.
            let group = CompositingGroup(opacity: opacity, bounds: bounds, clip: clip, mask: mask, filter: filter,
                                         blendMode: blendMode, isolated: isolated, layers: range.count)
            layers[range.lowerBound].groupsStarting.insert(group, at: 0)
        }

        /// @brief 当前图层及其起始合成组在绘制时实际覆盖的外包矩形；不可见或跳过绘制时返回 `.null`。
        fileprivate var paintBounds: CGRect {
            guard svgVisible, !skipsPainting else { return .null }
            let contentBounds: CGRect
            switch content {
            case .text, .inlineText, .positionedText: contentBounds = pathClip.map { clip.intersection($0.boundingBoxOfPath) } ?? clip
            default: contentBounds = graphicPaintBounds
            }
            return groupsStarting.reduce(contentBounds) { $0.union($1.bounds) }
        }

        /// @brief 供 SVG/CSS 滤镜计算输入源范围使用的墨迹外包矩形。
        fileprivate var filterInkBounds: CGRect {
            guard svgVisible, !skipsPainting else { return .null }
            let ink: CGRect
            switch content {
            case .text(_, let rect, _), .inlineText(_, let rect): ink = rect.intersection(clip)
            case .positionedText(let text), .graphicText(let text, _):
                let (path, transform) = text.cellOutline
                let glyphs = EBookSVGClips.map(path, through: transform).boundingBoxOfPath
                ink = (text.glyphFills + text.strokesBelow + text.strokesAbove)
                    .reduce(glyphs) { $0.union($1.path.boundingBoxOfPath) }.intersection(clip)
            case .fill(_, let rect): ink = rect.intersection(clip)
            default: ink = graphicPaintBounds
            }
            return groupsStarting.reduce(ink) { $0.union($1.filter?.bounds ?? .null) }
        }

        /**
         * @brief 计算局部矩形经变换并受图层矩形与矢量路径裁切后的可见外包矩形。
         *
         * @param rect 局部坐标系下的矩形。
         * @param transform 应用于该矩形的仿射变换。
         * @return 裁切后的可见外包矩形。
         */
        func visibleBounds(of rect: CGRect, transform: CGAffineTransform) -> CGRect {
            let bounds = rect.applying(transform).intersection(clip)
            guard !bounds.isEmpty, let pathClip else { return bounds }
            return Self.clippedBounds(of: CGPath(rect: rect, transform: nil), transform: transform,
                                      clip: clip, pathClip: pathClip)
        }

        /**
         * @brief 计算局部路径经变换并受图层矩形与矢量路径裁切后的可见外包矩形。
         *
         * @param path 局部坐标系下的几何路径。
         * @param transform 应用于该路径的仿射变换。
         * @return 裁切后的可见外包矩形。
         */
        func visibleBounds(of path: CGPath, transform: CGAffineTransform) -> CGRect {
            if let pathClip { return Self.clippedBounds(of: path, transform: transform, clip: clip, pathClip: pathClip) }
            return EBookSVGClips.map(path, through: transform).boundingBoxOfPath.intersection(clip)
        }

        /**
         * @brief 将路径经仿射变换与规范化后，与矢量裁切及矩形裁切求交并返回外包矩形。
         *
         * @param path 待裁切路径。
         * @param transform 路径变换矩阵，默认为单位矩阵。
         * @param clip 轴对齐矩形裁切框。
         * @param pathClip 矢量裁切路径。
         * @param rule 路径规范化使用的填充规则，默认为 `.winding`。
         * @return 交集区域的外包矩形；不相交或任一裁切为空时返回 `.null`。
         */
        private static func clippedBounds(of path: CGPath, transform: CGAffineTransform = .identity,
                                          clip: CGRect, pathClip: CGPath, rule: CGPathFillRule = .winding) -> CGRect {
            guard !pathClip.isEmpty, !clip.isEmpty else { return .null }
            let outline = EBookSVGClips.map(path, through: transform).normalized(using: rule)
            return outline.intersection(pathClip).intersection(CGPath(rect: clip, transform: nil)).boundingBoxOfPath
        }

        /// @brief 非正文文本类图形内容经图层裁切后的可见边界矩形（不含矢量标记与盒阴影）。
        var graphicBounds: CGRect {
            switch content {
            case .text, .inlineText, .positionedText, .boxShadow: return .null
            case .graphicText(_, let cell): return visibleBounds(of: cell, transform: .identity)
            case .fill(_, let rect), .image(_, let rect): return visibleBounds(of: rect, transform: .identity)
            case .background(let background): return visibleBounds(of: background.tiles.region, transform: .identity)
            case .positionedImage(let image):
                return visibleBounds(of: image.clip.map { image.rect.intersection($0) } ?? image.rect, transform: image.transform)
            case .imageAlternative(let alternative):
                return visibleBounds(of: CGRect(origin: .zero, size: alternative.size), transform: alternative.transform)
            case .embedded(let embedded): return visibleBounds(of: embedded.bounds, transform: embedded.transform)
            case .vector(let vector):
                guard let pathClip else { return vector.bounds.intersection(clip) }
                let fill = vector.fill.map { Self.clippedBounds(of: $0.path, clip: clip, pathClip: pathClip, rule: vector.fillRule) } ?? .null
                let stroke = vector.stroke.map { Self.clippedBounds(of: $0.path, clip: clip, pathClip: pathClip) } ?? .null
                return fill.union(stroke)
            }
        }

        /// @brief 图形绘制边界，在 `graphicBounds` 基础上补全盒阴影与矢量标记的可见范围。
        private var graphicPaintBounds: CGRect {
            if case .boxShadow(let shadow) = content { return visibleBounds(of: shadow.bounds, transform: .identity) }
            let shape = graphicBounds
            guard case .vector(let vector) = content, !vector.markerBounds.isEmpty else { return shape }
            return shape.union(visibleBounds(of: vector.markerBounds, transform: .identity))
        }
    }

    /**
     * @brief 遍历嵌套图层树时投影到页面根坐标系的图层视图。
     */
    struct ProjectedLayer {
        /// @brief 当前访问到的图层实例。
        let layer: Layer
        /// @brief 图层在嵌套图层树中的层级索引地址。
        let address: [Int]
        /// @brief 从当前图层局部空间到页面根坐标系的累计仿射变换。
        let transform: CGAffineTransform
        /// @brief 来自所有祖先嵌入容器的页面空间累计裁切路径。
        let ancestorClip: CGPath?
        /// @brief 当前图层在祖先上下文约束下是否允许文本选择。
        let selectable: Bool
        /// @brief 若图层位于拥有显式指针区域的嵌入容器内，记录该容器的层级地址。
        let pointerContainer: [Int]?

        /**
         * @brief 计算当前图层（可选与 `bounds` 求交）投影到页面空间后的矩形与矢量裁切。
         *
         * @param bounds 可选的局部坐标系限制矩形。
         * @return 页面空间下的裁切外包矩形及可选的精确矢量裁切路径。
         */
        func clip(in bounds: CGRect? = nil) -> (rect: CGRect, path: CGPath?) {
            let rect = bounds.map { layer.clip.intersection($0) } ?? layer.clip
            if rect.isEmpty { return (.null, nil) }
            if transform.isIdentity, ancestorClip == nil { return (rect, layer.pathClip) }
            var map = transform
            var path = CGPath(rect: rect, transform: &map)
            if let own = layer.pathClip { path = path.intersection(EBookSVGClips.map(own, through: transform)) }
            if let ancestorClip { path = path.intersection(ancestorClip) }
            return (path.boundingBoxOfPath, path)
        }
    }

    /**
     * @brief 深度优先遍历图层列表及其内部所有 `.embedded` 子图层树，并将累计变换与裁切投影给访问者。
     *
     * @param layers 顶层图层列表。
     * @param visit 接收每个投影后图层的访问闭包。
     */
    static func forEachLayer(_ layers: [Layer], _ visit: (ProjectedLayer) -> Void) {
        func walk(_ layers: [Layer], address: [Int], transform: CGAffineTransform, clip: CGPath?,
                  selectable: Bool, pointerContainer: [Int]?) {
            for (index, layer) in layers.enumerated() {
                let projection = ProjectedLayer(layer: layer, address: address + [index], transform: transform,
                                                ancestorClip: clip, selectable: selectable, pointerContainer: pointerContainer)
                visit(projection)
                if case .embedded(let embedded) = layer.content {
                    let ancestor = projection.clip()
                    guard !ancestor.rect.isEmpty else { continue }
                    let path = ancestor.path.map { $0.intersection(CGPath(rect: ancestor.rect, transform: nil)) }
                        ?? CGPath(rect: ancestor.rect, transform: nil)
                    walk(embedded.layers, address: projection.address, transform: embedded.transform.concatenating(transform),
                         clip: path, selectable: selectable && embedded.selectable,
                         pointerContainer: layer.pointerRegion == nil ? pointerContainer : projection.address)
                }
            }
        }
        walk(layers, address: [], transform: .identity, clip: nil, selectable: true, pointerContainer: nil)
    }

    /**
     * @brief 查找包含与指定布局文本范围重叠的省略号标记在页面空间下的可见矩形列表。
     *
     * @param layoutRange 待查询的布局文本 UTF-16 范围。
     * @return 所有匹配省略号标记的页面空间裁切边界矩形。
     */
    func ellipsisBounds(for layoutRange: Range<Int>) -> [CGRect] {
        var rectangles: [CGRect] = []
        Self.forEachLayer(layers) { item in
            guard item.selectable, item.layer.svgVisible, item.layer.elidedText.contains(where: { $0.overlaps(layoutRange) }),
                  case .graphicText(_, let cell) = item.layer.content else { return }
            let crop = item.clip()
            guard !crop.rect.isEmpty else { return }
            let outline = EBookSVGClips.map(cell, through: item.transform)
            let bounds = (crop.path.map { outline.intersection($0) } ?? outline).boundingBoxOfPath.intersection(crop.rect)
            if !bounds.isEmpty { rectangles.append(bounds) }
        }
        return rectangles
    }

    /// @brief 固定版面页面的逻辑尺寸（点）。
    let size: CGSize
    /// @brief 按绘制从底到顶顺序排列的顶层渲染图层集合。
    let layers: [Layer]
    /// @brief 带锚点标识的图形元素 DOM 路径到其页面空间边界矩形的映射。
    let graphicAnchors: [[Int]: CGRect]
    /// @brief 按源文本顺序排列的无障碍图形及排除文本区间表。
    private let accessibilitySourceItems: [AccessibilitySourceItem]
    /// @brief 页面任意图层是否使用了非 `.normal` 的混合模式，决定绘制时是否包裹整页隔离透明层。
    private let usesBlending: Bool

    /**
     * @brief 在页面坐标系下按绘制逆序执行指针命中测试，返回最顶层命中的图层及其树地址。
     *
     * @param point 页面坐标系中的测试点。
     * @return 命中的图层及其层级索引路径；未命中任何元素时返回 `nil`。
     */
    func pointerTarget(at point: CGPoint) -> (layer: Layer, address: [Int])? {
        func find(in layers: [Layer], at point: CGPoint, path: [Int]) -> (Layer, [Int])? {
            for index in layers.indices.reversed() {
                let layer = layers[index]
                guard !layer.excludesPointer, layer.clip.contains(point), layer.pathClip?.contains(point) != false else { continue }
                if layer.svgVisible, case .embedded(let embedded) = layer.content {
                    let local = point.applying(embedded.transform.inverted())
                    if let nested = find(in: embedded.layers, at: local, path: path + [index]) { return nested }
                }
                if layer.pointerContains(point) { return (layer, path + [index]) }
            }
            return nil
        }
        return find(in: layers, at: point, path: [])
    }

    /**
     * @brief 解析并排版固定版面章节或独立 SVG 文档，构建完整的可绘制页面图层树。
     *
     * @param chapter 待排版的电子书章节数据。
     * @param css 已解析的章节级联样式表。
     * @param text 章节正文的属性字符串。
     * @param definitionText SVG 定义子树（如 `<defs>`、`<clipPath>` 中被引用的文本）的属性字符串。
     * @param svgTextInstance 按需为 `<use>` 或省略号实例化 SVG 文本样式的闭包。
     * @param viewport 阅读器当前视口尺寸（用于解析 `device-width`/`device-height`）。
     * @param embeddedImage 当作为内嵌 SVG 图像渲染时提供的目标视口与拉伸配置，默认为 `nil`。
     * @param svgResources 可选的外部 SVG 文档资源缓存。
     * @param svgView 可选的 SVG 视图片段（`#svgView(...)` 或 `<view>`）覆盖参数。
     * @param additionalAnchorPaths 除带 `id` 元素外额外需要记录边界的锚点路径集合。
     * @param legacyPageImage 旧式单图整页适配模式下的目标图像元素路径。
     * @param layoutRange 将章节源文本范围映射到最终布局文本范围的闭包。
     * @param alternativeText 根据缺失图像的替代文案与源偏移生成属性字符串的闭包。
     * @param svgImageHasAspectRatio 判断指定图像引用是否具备固有宽高比的闭包。
     * @param svgIntrinsicSize 查询 SVG 图像固有尺寸与宽高比的闭包。
     * @param imageReference 将相对 `href` 解析为出版物资源引用的闭包。
     * @param imageSize 查询图像自然像素/逻辑尺寸的闭包。
     * @throws 若页面尺寸无法确定、超出资源展开上限或当前任务被取消时抛出错误。
     */
    init(chapter: EBookChapter, css: EBookCSS, text: NSAttributedString, hb: EBookHBText? = nil, definitionText: NSAttributedString,
         svgTextInstance: @escaping EBookTypography.SVGTextInstance,
         viewport: CGSize, embeddedImage: (viewport: CGSize, stretchesViewBox: Bool)? = nil,
         svgResources: EBookSVGResources? = nil,
         svgView: EBookSVGResources.View? = nil, additionalAnchorPaths: Set<[Int]> = [],
         legacyPageImage: [Int]? = nil,
         layoutRange: @escaping (Range<Int>) -> Range<Int>,
         alternativeText: @escaping (String, Int) -> NSAttributedString,
         svgImageHasAspectRatio: @escaping (EBookReference) -> Bool = { _ in true },
         svgIntrinsicSize: @escaping (EBookReference) -> EBookImageIntrinsicSize? = { _ in nil },
         imageReference: @escaping (String, String) -> EBookReference? = EBookReference.init(href:from:),
         imageSize: @escaping (EBookReference) -> CGSize?) throws {
        guard let size = embeddedImage?.viewport ?? Self.dimensions(chapter, viewport: viewport) else {
            throw PublicationReadError.invalidPackage
        }
        self.size = size
        let sheet = CGRect(origin: .zero, size: size)
        let root = chapter.elements.first
        let children = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
        let gradients = EBookSVGGradients(chapter: chapter, css: css, children: children, resources: svgResources)
        let scope = EBookSVGResources.Scope(chapter: chapter, css: css, children: children)
        let patterns = EBookSVGPatterns(scope: scope, resources: svgResources)
        let markers = EBookSVGMarkers(page: scope, resources: svgResources)
        let clips = EBookSVGClips(chapter: chapter, css: css, children: children, resources: svgResources)
        let masks = EBookSVGMasks(chapter: chapter, css: css, children: children, resources: svgResources)
        let filters = EBookSVGFilters(chapter: chapter, css: css, children: children, resources: svgResources)
        let textLayout = SVGTextLayout(chapter: chapter, css: css, children: children, text: text, hb: hb, definitionText: definitionText,
                                       svgTextInstance: svgTextInstance, layoutRange: layoutRange, svgResources: svgResources)
        let composer = Composer(textLayout: textLayout, children: children, size: size, gradients: gradients, patterns: patterns, markers: markers,
                                clips: clips, masks: masks, filters: filters, staticResource: false, rootView: svgView)
        let accessibility = Self.accessibilityArtworkSources(in: chapter, children: children)
        var anchors: [[Int]: CGRect] = [:]
        var accessibleArtwork: [[Int]: (bounds: CGRect, link: EBookChapter.Link?)] = [:]
        var resourceTextLayouts: [String: SVGTextLayout] = [:]
        var resourceComposers: [String: Composer] = [:]
        func resourceTextLayout(for scope: EBookSVGResources.Scope) throws -> SVGTextLayout {
            let path = scope.chapter.reference.path
            if path == chapter.reference.path { return textLayout }
            if let cached = resourceTextLayouts[path] { return cached }
            var appearance = LayoutAppearance(textBackend: hb == nil ? .defaultBackend : .harfBuzz)
            appearance.restorePublicationTypography()
            let typography = try EBookTypography(chapter: scope.chapter, stylesheet: scope.css, appearance: appearance)
            let resourceHB = try hb.map { _ in
                try typography.hbText(typography.attributed, chapter: scope.chapter, mode: typography.writingMode)
            }
            let layout = SVGTextLayout(chapter: scope.chapter, css: scope.css, children: scope.children,
                text: typography.attributed, hb: resourceHB, definitionText: typography.svgDefinitionText,
                svgTextInstance: typography.svgTextInstance, layoutRange: { $0 }, svgResources: nil)
            if resourceTextLayouts.count < 32 { resourceTextLayouts[path] = layout }
            return layout
        }
        var remainingResourceNodes = EBookSVGMasks.maximumExpandedNodes
        let resources = Resources(pageViewport: size, layoutRange: layoutRange, imageReference: imageReference,
                                  imageSize: imageSize, alternativeText: alternativeText,
                                  svgImageHasAspectRatio: svgImageHasAspectRatio,
                                  svgIntrinsicSize: svgIntrinsicSize,
                                  legacyPageImage: legacyPageImage,
                                  additionalAnchorPaths: additionalAnchorPaths,
                                  accessibilityArtworkPaths: Set(accessibility.labels.keys),
                                  clipTextLayout: resourceTextLayout(for:),
                                  consumeResourceNode: {
                                      guard remainingResourceNodes > 0 else { throw PublicationReadError.resourceLimit }
                                      remainingResourceNodes -= 1
                                  },
                                  resourceComposer: { scope in
                                      let path = scope.chapter.reference.path
                                      if let cached = resourceComposers[path] { return cached }
                                      let gradients = EBookSVGGradients(chapter: scope.chapter, css: scope.css,
                                                                             children: scope.children, resources: nil)
                                      let patterns = EBookSVGPatterns(scope: scope, resources: nil)
                                      let markers = EBookSVGMarkers(page: scope, resources: nil)
                                      let clips = EBookSVGClips(chapter: scope.chapter, css: scope.css,
                                                                     children: scope.children, resources: nil)
                                      let masks = EBookSVGMasks(chapter: scope.chapter, css: scope.css,
                                                                     children: scope.children, resources: nil)
                                      let filters = EBookSVGFilters(chapter: scope.chapter, css: scope.css, children: scope.children)
                                      let composer = try Composer(textLayout: resourceTextLayout(for: scope), children: scope.children,
                                                                  size: scope.chapter.fixedPageSize ?? size, gradients: gradients, patterns: patterns, markers: markers,
                                                                  clips: clips, masks: masks, filters: filters, staticResource: true)
                                      if resourceComposers.count < 32 { resourceComposers[path] = composer }
                                      return composer
                                  })
        var composed: [Layer]
        if let root, root.name == "svg" {
            composed = try composer.svg(root, in: sheet, clip: sheet, link: nil, resources: resources,
                                        stretchesViewBox: embeddedImage?.stretchesViewBox == true)
        } else if let root {
            composed = try composer.box(root, flow: sheet, containing: sheet, clip: sheet, link: nil, resources: resources).layers
        } else { composed = [] }
        var usesBlending = false
        Self.forEachLayer(composed) { item in
            if !usesBlending { usesBlending = item.layer.groupsStarting.contains { $0.blendMode != .normal } }
            let layer = item.layer
            guard item.selectable, layer.svgVisible,
                  !layer.anchorPaths.isEmpty || !layer.accessibilityArtworkPaths.isEmpty else { return }
            func projected(_ local: CGRect) -> CGRect {
                guard !local.isEmpty else { return .null }
                if let ancestor = item.ancestorClip {
                    var map = item.transform
                    return ancestor.intersection(CGPath(rect: local, transform: &map)).boundingBoxOfPath
                }
                return local.applying(item.transform)
            }
            if !layer.anchorPaths.isEmpty {
                let bounds = projected(layer.graphicBounds)
                if !bounds.isEmpty {
                    for path in layer.anchorPaths { anchors[path, default: .null] = anchors[path, default: .null].union(bounds) }
                }
            }
            guard !layer.skipsPainting, !layer.accessibilityArtworkPaths.isEmpty else { return }
            let local: CGRect
            switch layer.content {
            case .positionedText(let text):
                let (path, transform) = text.cellOutline
                local = layer.visibleBounds(of: path, transform: transform)
            case .text(_, let rect, _), .inlineText(_, let rect):
                local = layer.visibleBounds(of: rect, transform: .identity)
            default:
                local = layer.graphicBounds
            }
            let bounds = projected(local)
            guard !bounds.isEmpty else { return }
            for path in layer.accessibilityArtworkPaths {
                let artwork = accessibleArtwork[path]
                let link = layer.link
                accessibleArtwork[path] = (artwork?.bounds.union(bounds) ?? bounds,
                                           artwork == nil || artwork?.link == link ? link : nil)
            }
        }
        var sceneSegments = 500_000
        func clearGeometry(_ layers: inout [Layer]) {
            for index in layers.indices {
                if let node = layers[index].svgNode, case .vector(let vector) = layers[index].content {
                    layers[index].svgArtwork = try? EBookSVGReplay.artwork(vector, origin: node,
                                                                          remaining: &sceneSegments)
                    layers[index].svgNode = nil
                }
                layers[index].anchorPaths = []
                layers[index].accessibilityArtworkPaths = []
                layers[index].objectGeometry = nil
                if case .embedded(var embedded) = layers[index].content {
                    clearGeometry(&embedded.layers)
                    layers[index].content = .embedded(embedded)
                }
            }
        }
        clearGeometry(&composed)
        layers = composed
        graphicAnchors = anchors
        let graphics: [AccessibilitySourceItem] = chapter.elements.compactMap { element in
            guard let label = accessibility.labels[element.path], let artwork = accessibleArtwork[element.path] else { return nil }
            let graphic = AccessibilityGraphic(path: element.path, source: element.range, label: label, bounds: artwork.bounds, link: artwork.link)
            let offset = element.range.lowerBound
            return .init(source: offset..<offset, graphic: graphic)
        }
        let hiddenText = try chapter.hiddenSVGTextRanges(using: css)
        let exclusions = (accessibility.excluded + hiddenText).map { AccessibilitySourceItem(source: $0, graphic: nil) }
        accessibilitySourceItems = (graphics + exclusions).enumerated().sorted {
            ($0.element.source.lowerBound, $0.offset) < ($1.element.source.lowerBound, $1.offset)
        }.map(\.element)
        self.usesBlending = usesBlending
    }

    /// @brief 绘制固定版面块级或行内正文图层的回调类型（依次传入图层地址、布局范围、矩形、书写模式与上下文）。
    typealias DrawText = ([Int], Range<Int>, CGRect, EBookWritingMode, CGContext) -> Void
    /// @brief 绘制图像资源的回调类型（依次传入资源引用、目标矩形、上下文、建议解码尺寸、是否已定位与采样模式）。
    typealias DrawImage = (EBookReference, CGRect, CGContext, CGFloat?, Bool, EBookImageSampling) -> Void

    /**
     * @brief 在页面左上角坐标系下为指定文本范围创建 Core Text 排版帧。
     *
     * @param range 布局文本的 UTF-16 范围。
     * @param rect 页面坐标系中的目标矩形。
     * @param mode 文本书写模式（横排或竖排）。
     * @param height 参考页面高度，用于将左上角坐标翻转到 Core Text 底部原点坐标。
     * @param setter 已构建的 `CTFramesetter`。
     * @return 创建好的 `CTFrame` 实例。
     */
    #if !EBOOK_HB_ONLY
    static func textFrame(_ range: Range<Int>, in rect: CGRect, mode: EBookWritingMode,
                          height: CGFloat, using setter: CTFramesetter) -> CTFrame {
        let bounds = CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
        let attributes = [kCTFrameProgressionAttributeName: mode.progression.rawValue] as CFDictionary
        return CTFramesetterCreateFrame(setter, CFRange(location: range.lowerBound, length: range.count),
                                        CGPath(rect: bounds, transform: nil), attributes)
    }

    /**
     * @brief 在左上角坐标系上下文中裁切并绘制指定范围的 Core Text 文本帧。
     *
     * @param range 布局文本的 UTF-16 范围。
     * @param rect 目标绘制及裁切矩形。
     * @param mode 文本书写模式。
     * @param setter 已构建的 `CTFramesetter`。
     * @param context 目标 Core Graphics 绘制上下文。
     */
    static func drawTextFrame(_ range: Range<Int>, in rect: CGRect, mode: EBookWritingMode,
                              using setter: CTFramesetter, context: CGContext) {
        let frame = textFrame(range, in: rect, mode: mode, height: 0, using: setter)
        context.saveGState()
        context.clip(to: rect)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }
    #endif

    /// Captures the static subset of the same ordered layers used by native drawing.
    func appendArtwork(to builder: inout EBookPageArtwork.Builder, pageTransform: CGAffineTransform,
                       text: ([Int], inout EBookPageArtwork.Builder) throws -> Void,
                       image: (EBookReference, CGRect, Bool, CGFloat?, inout EBookPageArtwork.Builder) throws -> Void) throws {
        typealias ArtworkError = EBookPageArtwork.ArtworkError
        func append(_ layers: [Layer], in range: Range<Int>, scale: CGFloat, prefix: [Int] = [], skipping firstGroups: Int = 0,
                    to builder: inout EBookPageArtwork.Builder) throws {
            var index = range.lowerBound
            while index < range.upperBound {
                try Task.checkCancellation()
                let layer = layers[index]
                let groupIndex = index == range.lowerBound ? firstGroups : 0
                if layer.groupsStarting.indices.contains(groupIndex) {
                    let group = layer.groupsStarting[groupIndex]
                    guard group.mask == nil, group.filter == nil else { throw ArtworkError.unsupported }
                    guard [.normal, .multiply, .screen, .overlay, .darken, .lighten].contains(group.blendMode)
                    else { throw ArtworkError.unsupported }
                    let members = index..<(index + group.layers)
                    builder.commands.append(.save)
                    if let clip = group.clip { try builder.clip(clip) }
                    if group.isolated { builder.commands.append(.beginGroup(group.bounds, group.opacity, group.blendMode)) }
                    try append(layers, in: members, scale: scale, prefix: prefix, skipping: groupIndex + 1, to: &builder)
                    if group.isolated { builder.commands.append(.endGroup) }
                    builder.commands.append(.restore)
                    index = members.upperBound
                    continue
                }
                index += 1
                guard layer.svgVisible, !layer.skipsPainting, !layer.clip.isEmpty else { continue }
                builder.commands.append(.save)
                if !layer.clip.isInfinite { try builder.clip(CGPath(rect: layer.clip, transform: nil)) }
                if let clip = layer.paintClip { try builder.clip(clip) }
                switch layer.content {
                case .text, .inlineText:
                    try text(prefix + [index - 1], &builder)
                case .positionedText(let run), .graphicText(let run, _):
                    try run.appendArtwork(to: &builder)
                case let .fill(color, rect): try builder.fill(color, in: rect)
                case .vector:
                    guard let scene = layer.svgArtwork else { throw ArtworkError.unsupported }
                    builder.commands.append(.svg(scene))
                case let .image(reference, rect):
                    try image(reference, rect, false, nil, &builder)
                case .positionedImage(let placement):
                    guard placement.sampling == .auto else { throw ArtworkError.unsupported }
                    let transform = placement.transform
                    builder.commands.append(.transform(transform))
                    if let clip = placement.clip { try builder.clip(CGPath(rect: clip, transform: nil)) }
                    let width = placement.rect.width * hypot(transform.a, transform.b)
                    let height = placement.rect.height * hypot(transform.c, transform.d)
                    try image(placement.reference, placement.rect, true, max(width, height) * scale, &builder)
                case .embedded(let embedded):
                    let transform = embedded.transform
                    builder.commands.append(.transform(transform))
                    let density = max(hypot(transform.a, transform.b), hypot(transform.c, transform.d))
                    try append(embedded.layers, in: embedded.layers.indices, scale: scale * density, prefix: prefix + [index - 1], to: &builder)
                default: throw ArtworkError.unsupported
                }
                builder.commands.append(.restore)
            }
        }
        if usesBlending { builder.commands.append(.beginGroup(CGRect(origin: .zero, size: size), 1, .normal)) }
        try append(layers, in: layers.indices, scale: pageTransform.a, to: &builder)
        if usesBlending { builder.commands.append(.endGroup) }
        let paper = CGRect(origin: .zero, size: size).applying(pageTransform)
        builder.hits = try Self.staticHits(layers, parentClip: { paper.contains($0) },
                                            inverse: pageTransform.inverted())
    }

    private static func staticHits(_ layers: [Layer], parentClip: @escaping @Sendable (CGPoint) -> Bool,
                                   inverse: CGAffineTransform) throws -> [EBookPageArtwork.Hit] {
        var hits: [EBookPageArtwork.Hit] = []
        for layer in layers where !layer.excludesPointer {
            try Task.checkCancellation()
            let clip = layer.clip, pathClip = layer.pathClip.map(FrozenHitPath.init)
            let admitted: @Sendable (CGPoint) -> Bool = {
                let point = $0.applying(inverse)
                return parentClip($0) && clip.contains(point) && pathClip?.path.contains(point) != false
            }
            if layer.svgVisible, case .embedded(let embedded) = layer.content {
                let childInverse = inverse.concatenating(embedded.transform.inverted())
                // A nested hit takes precedence over its container's own pointer region.
                if let contains = staticPointer(for: layer) {
                    hits.append(.init(link: layer.link, contains: { admitted($0) && contains($0.applying(inverse)) }))
                }
                hits += try staticHits(embedded.layers, parentClip: admitted, inverse: childInverse)
            } else if let contains = staticPointer(for: layer) {
                hits.append(.init(link: layer.link, contains: { admitted($0) && contains($0.applying(inverse)) }))
            }
        }
        return hits
    }

    private static func staticPointer(for layer: Layer) -> (@Sendable (CGPoint) -> Bool)? {
        switch layer.pointerRegion {
        case .excluded: return nil
        case let .paths(fill, rule, stroke):
            return pathHit(fill: fill, rule: rule, stroke: stroke)
        case .content, nil:
            switch layer.content {
            case .vector(let vector):
                return pathHit(fill: vector.fill?.path, rule: vector.fillRule, stroke: vector.stroke?.path)
            case .positionedText(let run), .graphicText(let run, _):
                let (outline, transform) = run.cellOutline
                let shape = FrozenHitPath(EBookSVGClips.map(outline, through: transform))
                return { shape.path.contains($0) }
            case .text(_, let rect, _), .inlineText(_, let rect), .image(_, let rect): return { rect.contains($0) }
            case .positionedImage(let image):
                let inverse = image.transform.inverted(), rect = image.rect, clip = image.clip
                return {
                    let local = $0.applying(inverse)
                    return rect.contains(local) && clip?.contains(local) != false
                }
            default: return nil
            }
        }
    }

    private static func pathHit(fill: CGPath?, rule: CGPathFillRule, stroke: CGPath?)
        -> @Sendable (CGPoint) -> Bool {
        let fill = fill.map(FrozenHitPath.init), stroke = stroke.map(FrozenHitPath.init)
        let evenOdd = rule == .evenOdd
        return { fill?.path.contains($0, using: evenOdd ? .evenOdd : .winding) == true || stroke?.path.contains($0) == true }
    }

    // CGPath has no Sendable declaration. An immutable copy captures no mutable paths or layout state.
    private struct FrozenHitPath: @unchecked Sendable {
        let path: CGPath
        init(_ path: CGPath) { self.path = path.copy() ?? CGPath(rect: .zero, transform: nil) }
    }

    /**
     * @brief 将整张固定版面页面绘制到目标图形上下文中。
     *
     * 若页面内任意图层使用了混合模式，则自动包裹一层与页面等大的隔离透明层，
     * 避免与阅读器外部纸张背景发生错误混合。
     *
     * @param context 目标 Core Graphics 绘制上下文。
     * @param scale 当前输出设备的点到像素缩放因子。
     * @param drawText 绘制正文文本图层的回调；不需要绘制正文时可传 `nil`。
     * @param drawImage 绘制图像资源的回调；不需要绘制图像时可传 `nil`。
     */
    func draw(in context: CGContext, scale: CGFloat,
              drawText: DrawText?, drawImage: DrawImage?) {
        // A book page or an SVG image has its own backdrop. The reader's paper and an image's host are outside it.
        if usesBlending { context.beginTransparencyLayer(in: CGRect(origin: .zero, size: size), auxiliaryInfo: nil) }
        Self.drawLayers(layers, in: context, scale: scale, drawText: drawText, drawImage: drawImage)
        if usesBlending { context.endTransparencyLayer() }
    }

    /**
     * @brief 递归绘制一组固定版面图层及其嵌套的合成组、裁切、蒙版和滤镜效果。
     *
     * @param layers 待绘制的有序图层列表。
     * @param context 目标 Core Graphics 绘制上下文。
     * @param scale 当前绘制缩放因子，默认为 `1`。
     * @param maskPixels 可选的离屏蒙版/滤镜位图像素预算上限。
     * @param drawText 可选的正文绘制回调。
     * @param drawImage 可选的图像绘制回调。
     */
    static func drawLayers(_ layers: [Layer], in context: CGContext, scale: CGFloat = 1, maskPixels: Int? = nil,
                           drawText: DrawText? = nil,
                           drawImage: DrawImage? = nil) {
        func drawLayer(_ layer: EBookFixedPage.Layer, at index: Int, in context: CGContext, scale: CGFloat, limit: Int?) {
            guard layer.svgVisible, !layer.skipsPainting, !layer.clip.isEmpty else { return }
            context.saveGState()
            context.clip(to: layer.clip)
            if let clip = layer.paintClip {
                context.addPath(clip)
                context.clip()
            }
            switch layer.content {
            case let .text(range, rect, mode):
                drawText?([index], range, rect, mode, context)
            case let .inlineText(lines, rect):
                if drawText == nil {
                    context.clip(to: rect)
                    for line in lines { line.drawEmbeddedText(in: context) }
                } else {
                    drawText?([index], 0..<0, rect, lines.first?.mode ?? .horizontal, context)
                }
            case .embedded(let embedded):
                context.concatenate(embedded.transform)
                let density = max(hypot(embedded.transform.a, embedded.transform.b), hypot(embedded.transform.c, embedded.transform.d))
                let nestedText: DrawText? = drawText.map { text in
                    { address, range, rect, mode, canvas in text([index] + address, range, rect, mode, canvas) }
                }
                drawLayers(embedded.layers, in: context, scale: scale * density, maskPixels: limit,
                           drawText: nestedText, drawImage: drawImage)
            case .positionedText(let positioned), .graphicText(let positioned, _):
                positioned.draw(in: context, pixelLimit: limit, drawImage: drawImage)
            case let .image(reference, rect): drawImage?(reference, rect, context, nil, false, .auto)
            case .positionedImage(let image):
                context.concatenate(image.transform)
                if let clip = image.clip { context.clip(to: clip) }
                let width = image.rect.width * hypot(image.transform.a, image.transform.b)
                let height = image.rect.height * hypot(image.transform.c, image.transform.d)
                drawImage?(image.reference, image.rect, context, max(width, height) * scale, true, image.sampling)
            case .imageAlternative(let alternative):
                context.concatenate(alternative.transform)
                context.clip(to: CGRect(origin: .zero, size: alternative.size))
                for row in alternative.rows {
                    EBookHBText.draw(row, at: CGPoint(x: row.origin.x, y: row.origin.y), in: context)
                }
                #if !EBOOK_HB_ONLY
                guard let frame = alternative.frame else { break }
                context.translateBy(x: 0, y: alternative.size.height)
                context.scaleBy(x: 1, y: -1)
                context.textMatrix = .identity
                CTFrameDraw(frame, context)
                #endif
            case let .fill(color, rect):
                context.setFillColor(color)
                context.fill(rect)
            case .background(let background):
                background.draw(in: context, limit: limit) { reference, rect, canvas, decodeSize in
                    drawImage?(reference, rect, canvas, decodeSize, false, .auto)
                }
            case .boxShadow(let shadow): shadow.draw(in: context, limit: limit)
            case .vector(let vector):
                if !EBookSVGReplay.replay(layer.svgArtwork, in: context) {
                    vector.draw(in: context, scale: scale, pixelLimit: limit, drawImage: drawImage)
                }
            }
            context.restoreGState()
        }
        func draw(_ range: Range<Int>, in context: CGContext, scale: CGFloat, limit: Int?, skipping firstGroups: Int = 0) {
            var index = range.lowerBound
            while index < range.upperBound {
                let layer = layers[index]
                let groupIndex = index == range.lowerBound ? firstGroups : 0
                guard layer.groupsStarting.indices.contains(groupIndex) else {
                    drawLayer(layer, at: index, in: context, scale: scale, limit: limit)
                    index += 1
                    continue
                }
                let group = layer.groupsStarting[groupIndex]
                let members = index..<(index + group.layers)
                context.saveGState()
                if let clip = group.clip {
                    context.addPath(clip)
                    context.clip()
                }
                if let mask = group.mask {
                    let applied = mask.apply(in: context, within: group.bounds, pixelLimit: limit) { layers, bitmap, scale, limit in
                        drawLayers(layers, in: bitmap, scale: scale, maskPixels: limit, drawImage: drawImage)
                    } drawImage: { reference, rect, bitmap, decodeSize in
                        drawImage?(reference, rect, bitmap, decodeSize, false, .auto)
                    }
                    if !applied { context.clip(to: .zero) }
                }
                if group.isolated {
                    context.setAlpha(group.opacity)
                    context.setBlendMode(group.blendMode)
                    context.beginTransparencyLayer(in: group.bounds, auxiliaryInfo: nil)
                }
                if let filter = group.filter {
                    filter.draw(in: context, limit: limit, drawImage: drawImage) { bitmap, density, budget in
                        draw(members, in: bitmap, scale: density, limit: budget, skipping: groupIndex + 1)
                    }
                } else {
                    draw(members, in: context, scale: scale, limit: limit, skipping: groupIndex + 1)
                }
                if group.isolated { context.endTransparencyLayer() }
                context.restoreGState()
                index = members.upperBound
            }
        }
        draw(layers.indices, in: context, scale: scale, limit: maskPixels)
    }

    /**
     * @brief 判断给定章节 DOM 元素是否属于纯图形锚点片段（如图像、SVG 基本图形或无正文文本的 SVG 容器）。
     *
     * @param element 待检查的章节元素。
     * @return 若该元素应作为图形锚点追踪其页面矩形则返回 `true`。
     */
    public static func isGraphicFragment(_ element: EBookChapter.Element) -> Bool {
        if element.name == "img" || (element.name == "object" && element.image != nil) { return true }
        guard element.namespace == EBookMarkup.svgNamespace || element.name == "svg" else { return false }
        switch element.name {
        case "image", "use", "rect", "circle", "ellipse", "line", "polyline", "polygon", "path": return true
        case "svg", "g", "a": return element.range.isEmpty
        default: return false
        }
    }

    /**
     * @brief 供辅助功能按阅读顺序遍历的固定版面内容片段。
     */
    enum AccessibilityContent {
        /// @brief 连续可见正文文本的源文本 UTF-16 范围。
        case text(Range<Int>)
        /// @brief 具备无障碍标签与页面边界的图形元素。
        case image(AccessibilityGraphic)
    }

    /**
     * @brief 按源文本阅读顺序交错切分页面中的可见文本片段与无障碍图形项，自动跳过隐藏文本与元数据。
     *
     * @param sourceLength 章节源文本的总 UTF-16 长度。
     * @return 有序的无障碍内容片段列表。
     */
    func accessibilityContent(sourceLength: Int) -> [AccessibilityContent] {
        var offset = 0
        var parts: [AccessibilityContent] = []
        for item in accessibilitySourceItems {
            if offset < item.source.lowerBound {
                parts.append(.text(offset..<item.source.lowerBound))
            }
            if let graphic = item.graphic { parts.append(.image(graphic)) }
            offset = max(offset, item.source.upperBound)
        }
        if offset < sourceLength { parts.append(.text(offset..<sourceLength)) }
        return parts
    }

    /**
     * @brief 扫描章节元素提取图像与 SVG 图形的无障碍标签，并收集应从正文朗读中排除的文本范围。
     *
     * @param chapter 源电子书章节。
     * @param children 父路径到直接子元素列表的索引表。
     * @return 图形元素路径到无障碍标签的字典，以及需要排除的源文本范围列表。
     */
    private static func accessibilityArtworkSources(in chapter: EBookChapter, children: [[Int]: [EBookChapter.Element]])
        -> (labels: [[Int]: String], excluded: [Range<Int>]) {
        let text = chapter.text.string as NSString
        func normalize(_ value: String) -> String? {
            let words = value.split(whereSeparator: \.isWhitespace)
            return words.isEmpty ? nil : words.joined(separator: " ")
        }
        func spoken(_ element: EBookChapter.Element) -> String? {
            normalize(text.substring(with: NSRange(element.range)))
        }
        func references(_ value: String?) -> String? {
            value.flatMap { value in
                normalize(value.split(whereSeparator: \.isWhitespace).compactMap {
                    chapter.element(withFragment: String($0)).flatMap(spoken)
                }.joined(separator: " "))
            }
        }
        let graphics = svgShapeNames.union(["svg", "g", "a", "image", "use", "switch"])
        let metadata: Set<String> = ["title", "desc", "metadata"]
        let hidden = Set(chapter.elements.lazy.filter { $0.attributes["aria-hidden"]?.lowercased() == "true" }.map(\.path))
        var atomic: Set<[Int]> = []
        var labels: [[Int]: String] = [:]
        var excluded: [Range<Int>] = []
        for element in chapter.elements {
            let isSVG = element.namespace == EBookMarkup.svgNamespace
            let isImage = isSVG ? element.name == "image" : element.name == "img"
            let suppressed = (!hidden.isEmpty || !atomic.isEmpty) && (0...element.path.count).contains { depth in
                let path = Array(element.path.prefix(depth))
                return hidden.contains(path) || atomic.contains(path)
            }
            if isSVG && (metadata.contains(element.name) || suppressed) {
                if !element.range.isEmpty { excluded.append(element.range) }
                continue
            }
            guard !suppressed, !element.isFormula, isImage || (isSVG && graphics.contains(element.name)) else { continue }
            let role = element.attributes["role"]?.split(whereSeparator: \.isWhitespace).first
            guard role != "presentation", role != "none" else { continue }
            let direct = children[element.path, default: []]
            let title = direct.first { $0.name == "title" }.flatMap(spoken)
            let description = direct.first { $0.name == "desc" }.flatMap(spoken)
            let name = references(element.attributes["aria-labelledby"])
                ?? element.attributes["aria-label"].flatMap(normalize)
                ?? element.attributes["alt"].flatMap(normalize) ?? title
            let details = references(element.attributes["aria-describedby"]) ?? description
            let parts = [name, details == name ? nil : details].compactMap { $0 }
            guard !parts.isEmpty else { continue }
            labels[element.path] = parts.joined(separator: ", ")
            if isImage || role == "img" || role == "graphics-symbol" {
                atomic.insert(element.path)
                if !element.range.isEmpty { excluded.append(element.range) }
            }
        }
        return (labels, excluded)
    }

    /**
     * @brief 解析固定版面章节或 SVG 文档的逻辑页面尺寸。
     *
     * 对独立 SVG 优先依据 `viewBox`、`width`/`height` 与 `<meta name="viewport">` 确定画布尺寸；
     * 对 XHTML 固定版面则依次使用视口元标签或章节预设的 `fixedPageSize`。
     *
     * @param chapter 目标电子书章节。
     * @param viewport 设备或阅读容器视口尺寸，用于解析 `device-width`/`device-height`。
     * @param embeddedSVG 当前章节是否作为内嵌 SVG 图像（而非独立整页）求尺寸，默认为 `false`。
     * @return 合法的页面逻辑尺寸；无法确定或超出上限时返回 `nil`。
     */
    public static func dimensions(_ chapter: EBookChapter, viewport: CGSize, embeddedSVG: Bool = false) -> CGSize? {
        if let root = chapter.elements.first, root.name == "svg" {
            let box = viewBox(root)
            // A standalone EPUB SVG uses its viewBox as the book page's containing block.
            if !embeddedSVG, let box, !box.isEmpty { return box.size }
            func authoredLength(_ attribute: String) -> CGFloat? {
                guard let value = root.attributes[attribute], !value.hasSuffix("%"),
                      let size = length(value), size > 0 else { return nil }
                return size
            }
            let width = authoredLength("width")
            let height = authoredLength("height")
            if let width, let height { return CGSize(width: width, height: height) }
            if let box, !box.isEmpty {
                let scale = width.map { $0 / box.width } ?? height.map { $0 / box.height } ?? 1
                let size = CGSize(width: box.width * scale, height: box.height * scale)
                guard size.width <= 32_768, size.height <= 32_768 else { return nil }
                return size
            }
            if !embeddedSVG {
                return chapter.viewport.flatMap { viewportDimensions($0, device: viewport) } ?? chapter.fixedPageSize
                    ?? CGSize(width: width ?? 300, height: height ?? 150)
            }
        }
        return chapter.viewport.flatMap { viewportDimensions($0, device: viewport) } ?? chapter.fixedPageSize
    }

    /**
     * @brief 解析 HTML `<meta name="viewport">` 内容字符串中的固定宽高尺寸。
     *
     * @param viewport 视口属性原始字符串（如 `"width=600, height=800"`）。
     * @param device 可选的设备视口尺寸，用于替换 `device-width` 与 `device-height`。
     * @return 宽高均在 `(0, 32768]` 范围内时返回解析结果，否则返回 `nil`。
     */
    public static func viewportDimensions(_ viewport: String, device: CGSize? = nil) -> CGSize? {
        var width: CGFloat?
        var height: CGFloat?
        for token in viewport.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let pair = token.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            guard pair.count == 2 else { continue }
            switch pair[0] {
            case "width" where width == nil:
                width = pair[1] == "device-width" ? device?.width : Double(pair[1]).map { CGFloat($0) }
            case "height" where height == nil:
                height = pair[1] == "device-height" ? device?.height : Double(pair[1]).map { CGFloat($0) }
            default: break
            }
        }
        guard let width, let height, width > 0, width <= 32_768, height > 0, height <= 32_768
            else { return nil }
        return CGSize(width: width, height: height)
    }

    /**
     * @brief 检查外部 SVG 作用域中某个蒙版、标记或引用子树是否完全受固定版面渲染器支持。
     *
     * @param scope 目标元素所属的 SVG 文档作用域。
     * @param root 子树根元素。
     * @param viewport 子树求值时的参考视口尺寸。
     * @return 子树中所有引用的元素与特性均受支持时返回 `true`。
     */
    static func supportsMaskContent(in scope: EBookSVGResources.Scope, root: EBookChapter.Element, viewport: CGSize) -> Bool {
        supports(scope.chapter, css: scope.css, maskContent: (root, viewport))
    }

    /// @brief 默认在固定版面中拥有独立布局盒的 HTML/SVG 块级与替换元素标签名集合。
    private static let fixedBoxes: Set<String> = ["address", "article", "aside", "blockquote", "caption", "dd", "div", "dl", "dt", "figcaption",
        "figure", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "html", "img", "li", "main", "nav", "object", "ol", "p",
        "pre", "section", "svg", "table", "td", "th", "ul", "body"]

    /// @brief 表格相关 HTML 标签与其原生 CSS `display` 值的映射表。
    private static let tableDisplay = ["caption": "table-caption", "table": "table", "td": "table-cell", "th": "table-cell",
                                       "thead": "table-header-group", "tbody": "table-row-group", "tfoot": "table-footer-group",
                                       "tr": "table-row", "colgroup": "table-column-group", "col": "table-column"]

    /**
     * @brief 判断元素根据其标签类型和计算样式是否拥有独立的固定版面布局盒。
     *
     * @param element 目标章节元素。
     * @param style 该元素的计算 CSS 声明。
     * @return 拥有独立布局盒时返回 `true`。
     */
    private static func ownsFixedBox(_ element: EBookChapter.Element, style: [String: String]) -> Bool {
        fixedBoxes.contains(element.name) || ["absolute", "relative", "fixed"].contains(style["position"]?.lowercased() ?? "")
            || ["block", "flex", "-webkit-flex", "inline-block", "inline-flex", "-webkit-inline-flex", "inline-table"].contains(style["display"] ?? "")
            || EBookGridLayout.Display(style["display"]) != nil
            || (element.name == "math" && element.attributes["display"] == "block")
    }

    /**
     * @brief 校验整个章节（或指定的蒙版/引用子树）使用的 HTML/CSS 与 SVG 特性是否均受固定版面引擎支持。
     *
     * @param chapter 待校验的章节。
     * @param css 章节对应的级联样式表。
     * @param svgResources 可选的外部 SVG 资源表。
     * @param embeddedSVGSize 当作为内嵌 SVG 校验时使用的视口尺寸。
     * @param maskContent 若非 `nil`，则仅校验该根元素实际使用到的蒙版/引用子树。
     * @return 未取消且全部特性均受支持时返回 `true`。
     */
    static func supports(_ chapter: EBookChapter, css: EBookCSS, svgResources: EBookSVGResources? = nil,
                         embeddedSVGSize: CGSize? = nil,
                         maskContent: (root: EBookChapter.Element, viewport: CGSize)? = nil) -> Bool {
        guard let size = maskContent?.viewport ?? embeddedSVGSize ?? dimensions(chapter, viewport: CGSize(width: 1024, height: 768))
            else { return false }
        let svgElements = svgShapeNames.union(["svg", "symbol", "g", "switch", "defs", "use", "a", "image", "foreignobject", "title", "desc", "metadata", "view",
                                               "tspan", "textpath", "stop", "clippath", "mask", "pattern", "marker"])
            .union(EBookMarkup.svgTextRoots).union(EBookMarkup.svgFlowBlocks)
            .union(EBookMarkup.svgFlowSpans).union(EBookMarkup.svgFlowRegions)
            .union(EBookSVGGradients.elementNames)
        let children = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
        let gradients = EBookSVGGradients(chapter: chapter, css: css, children: children, resources: svgResources)
        let clips = EBookSVGClips(chapter: chapter, css: css, children: children, resources: svgResources)
        let masks = EBookSVGMasks(chapter: chapter, css: css, children: children, resources: svgResources)
        let filters = EBookSVGFilters(chapter: chapter, css: css, children: children, resources: svgResources)
        let selected = maskContent.map { masks.elementsUsed(by: $0.root, clips: clips) }
        let elements = selected.map { paths in chapter.elements.filter { paths.contains($0.path) } } ?? chapter.elements
        let scope = EBookSVGResources.Scope(chapter: chapter, css: css, children: children)
        let patterns = EBookSVGPatterns(scope: scope, resources: svgResources)
        let markers = EBookSVGMarkers(page: scope, resources: svgResources)
        let clipTextReferences = Set(elements.compactMap { element -> [Int]? in
            guard element.name == "use", chapter.element(at: Array(element.path.dropLast()))?.name == "clippath",
                  let href = element.attributes["href"], let reference = EBookReference(href: href, from: chapter.reference.path),
                  reference.path == chapter.reference.path,
                  let target = reference.fragment.flatMap(chapter.element(withFragment:)),
                  EBookMarkup.svgTextRoots.contains(target.name), target.svgDefinitionRange != nil else { return nil }
            return target.path
        })
        var svgStyles: [[Int]: [String: String]] = [:]
        var svgViewports: [[Int]: CGSize] = [:]
        var svgTextPaths = Set<[Int]>()
        var omittedSVGTextPaths = Set<[Int]>()
        var legacyFlowPaths = Set<[Int]>()
        var flowGeometryPaths = Set<[Int]>()
        var clipDefinitions = Set<[Int]>()
        var clipTextPaths = Set<[Int]>()
        var maskDefinitions = Set<[Int]>()
        var filterDefinitions = Set<[Int]>()
        var displayNone = Set<[Int]>()
        var validatedUses = Set<EBookReference>()
        return !Task.isCancelled && elements.allSatisfy { element in
            let isSVG = element.namespace == EBookMarkup.svgNamespace || element.name == "svg"
            let style = css.svgDeclarations(for: element)
            let parent = Array(element.path.dropLast())
            let display = style["display"] ?? (isSVG ? element.attributes["display"] : nil)
            if displayNone.contains(parent) || display?.lowercased() == "none" {
                displayNone.insert(element.path)
                // SVG definitions remain available to references from outside this subtree.
                if !isSVG { return true }
            }
            if isSVG, element.name == "filter" || filterDefinitions.contains(parent) {
                filterDefinitions.insert(element.path)
                return true
            }
            let textRoot = EBookMarkup.svgTextRoots.contains(element.name)
            let clipText = isSVG && (clipTextPaths.contains(parent) || (textRoot
                && (clipDefinitions.contains(parent) || (clipTextReferences.contains(element.path) && !maskDefinitions.contains(parent)))))
            if isSVG {
                if omittedSVGTextPaths.contains(parent)
                    || ((svgTextPaths.contains(parent) || clipTextPaths.contains(parent)) && display?.lowercased() == "none") {
                    omittedSVGTextPaths.insert(element.path)
                    return true
                }
                guard svgElements.contains(element.name) else { return false }
                let flow = element.name == "flowroot" || legacyFlowPaths.contains(parent)
                let region = EBookMarkup.svgFlowRegions.contains(element.name)
                let flowGeometry = region || flowGeometryPaths.contains(parent)
                if flow { legacyFlowPaths.insert(element.path) }
                if flowGeometry {
                    guard flow, region || svgShapeNames.contains(element.name)
                            || ["g", "use", "title", "desc", "metadata"].contains(element.name) else { return false }
                    flowGeometryPaths.insert(element.path)
                } else if EBookMarkup.svgFlowBlocks.contains(element.name) || EBookMarkup.svgFlowSpans.contains(element.name) {
                    guard flow else { return false }
                }
                let inherited = svgStyles[parent] ?? (maskContent == nil ? [:]
                    : EBookSVGMasks.inheritedPaint(for: element, in: scope, keys: svgInheritedStyles))
                let properties = svgProperties(element, css: style, inherited: inherited)
                if element.name == "path", let data = properties["d"], !supportsPathDataSize(data) { return false }
                guard clips.supports(properties["clip-path"]) else { return false }
                if !EBookSVGGradients.elementNames.contains(element.name), element.name != "pattern",
                   !supportsSVGTransform(element, style: properties,
                                         outerViewport: element.name == "svg" && svgViewports[parent] == nil,
                                         allowsContainerBox: !flowGeometry && !clipDefinitions.contains(parent)) { return false }
                if element.name == "mask" || maskDefinitions.contains(parent) {
                    maskDefinitions.insert(element.path)
                }
                if element.name == "clippath" {
                    clipDefinitions.insert(element.path)
                    return true
                }
                if clipDefinitions.contains(parent), !textRoot {
                    return svgShapeNames.contains(element.name) || ["use", "title", "desc", "metadata"].contains(element.name)
                }
                svgStyles[element.path] = properties.filter { svgCarriedStyles.contains($0.key) }
                var viewport = svgViewports[parent] ?? size
                if element.name == "svg" || element.name == "symbol" {
                    if svgViewports[parent] != nil {
                        guard let frame = nestedViewport(properties, in: viewport) else { return false }
                        viewport = frame.size
                    }
                    viewport = viewBox(element)?.size ?? viewport
                }
                if element.name == "mask", EBookSVGMasks.usesObjectContent(element) { viewport = CGSize(width: 1, height: 1) }
                if element.name == "marker" { viewport = viewBox(element)?.size ?? viewport }
                svgViewports[element.path] = viewport
                guard clipText || masks.supports(properties, viewport: viewport) else { return false }
                if element.name == "textpath" {
                    guard svgTextPaths.contains(parent),
                          supportsSVGTextPath(properties, in: chapter, css: css, resources: svgResources) else { return false }
                } else if element.name == "use",
                          let target = useTarget(properties["href"], from: element, in: chapter, resources: svgResources) {
                    if target.element.name == "svg" || target.element.name == "symbol" {
                        let declarations = target.scope?.css ?? css
                        let own = svgProperties(target.element, css: declarations.svgDeclarations(for: target.element,
                            instanceRoot: target.element.path, instanceVariables: css.computedVariables(for: element)),
                                                inherited: [:])
                        guard useViewport(properties, for: own, in: viewport) != nil else { return false }
                    }
                    if let scope = target.scope, validatedUses.insert(target.reference).inserted,
                       !supportsMaskContent(in: scope, root: target.element, viewport: viewBox(target.element)?.size ?? viewport) {
                        return false
                    }
                }
                if !flowGeometry, svgShapeNames.contains(element.name) || element.name == "use" ||
                    (!clipText && (textRoot || svgTextPaths.contains(parent))) {
                    guard gradients.supportsPaint(properties["fill"]),
                          gradients.supportsPaint(properties["stroke"]),
                          patterns.supportsPaint(properties["fill"], viewport: viewport, inheritedKeys: svgInheritedStyles),
                          patterns.supportsPaint(properties["stroke"], viewport: viewport, inheritedKeys: svgInheritedStyles) else { return false }
                    for property in EBookSVGMarkers.properties {
                        if let definition = markers.definition(for: properties[property]),
                           definition.reference.path != chapter.reference.path,
                           let dimensions = definition.size(in: viewport),
                           !supportsMaskContent(in: definition.scope, root: definition.element,
                                                viewport: viewBox(definition.element)?.size ?? dimensions) { return false }
                    }
                }
                if !flowGeometry, textRoot || svgTextPaths.contains(parent) {
                    if !textRoot, let clip = properties["clip-path"], clip != "none" { return false }
                    if !clipText, !textRoot, EBookSVGMasks.usesMask(properties) { return false }
                    if !clipText, !textRoot, filters.applies(properties["filter"]) { return false }
                    guard supportsSVGText(element, properties: properties, geometryOnly: clipText) else { return false }
                    svgTextPaths.insert(element.path)
                    if clipText { clipTextPaths.insert(element.path) }
                } else if element.name == "tspan" {
                    return false
                }
                if element.name == "pattern" { return true }
                if EBookSVGGradients.elementNames.contains(element.name) {
                    let transform = style["transform"] ?? element.attributes["gradientTransform"]
                        ?? element.attributes["gradienttransform"]
                    return transform == nil || transform == "none" || transform.flatMap(affine) != nil
                }
                if !clipText {
                    guard svgOpacity(properties["opacity"], inheriting: 1) != nil else { return false }
                    guard filters.supports(properties["filter"]) else { return false }
                }
            }
            if element.name == "canvas" { return false }
            guard EBookWritingMode.supportsCSS(in: style) else { return false }
            if let display = style["display"], !["none", "block", "inline", "inline-block"].contains(display),
               display != tableDisplay[element.name], isSVG || (EBookGridLayout.Display(display) == nil
                && !["flex", "-webkit-flex", "inline-flex", "-webkit-inline-flex", "inline-table"].contains(display)) { return false }
            let position = style["position"]?.lowercased()
            if let position, !["static", "absolute", "relative", "fixed"].contains(position) { return false }
            if !isSVG {
                if let clip = style["clip-path"], clip != "none" {
                    guard ownsFixedBox(element, style: style), clips.supports(clip) else { return false }
                }
                if let value = style["opacity"] {
                    guard let opacity = svgOpacity(value, inheriting: 1),
                          ownsFixedBox(element, style: style)
                            || (opacity == 1 && value.lowercased() != "inherit") else { return false }
                }
                if EBookSVGFilters.usesFilter(style["filter"]) {
                    guard filters.supports(style["filter"]),
                          ownsFixedBox(element, style: style) || !filters.applies(style["filter"]) else { return false }
                }
                if EBookSVGMasks.usesMask(style) {
                    guard ownsFixedBox(element, style: style), masks.supports(style, viewport: size) else { return false }
                }
            }
            if !isSVG, let value = transformValue(style) {
                let reference = CGRect(x: 0, y: 0, width: 100, height: 100)
                guard ownsFixedBox(element, style: style),
                      !["td", "th", "caption"].contains(element.name),
                      htmlTransform(value, style: style, border: reference, content: reference, em: 16, viewport: size) != nil
                else { return false }
            }
            if position == "fixed" || style["float"] == nil || style["float"] == "none" { return true }
            guard !isSVG, let container = chapter.element(at: parent) else { return false }
            return ["flex", "-webkit-flex"].contains(css.declarations(for: container)["display"] ?? "")
        }
    }

    /**
     * @brief 合并 SVG 元素的继承样式、表现属性与 CSS 声明，并规范化关键字及继承语义。
     *
     * @param element 目标 SVG 元素。
     * @param css 匹配该元素的 CSS 声明字典。
     * @param inherited 从祖先传递下来的继承样式字典。
     * @return 合并与规范化后的最终 SVG 属性表。
     */
    private static func svgProperties(_ element: EBookChapter.Element, css: [String: String],
                                      inherited: [String: String]) -> [String: String] {
        let attributes = EBookSVGMarkers.presentationAttributes(element.attributes)
        var properties = inherited.merging(attributes) { _, new in new }.merging(css) { _, new in new }
        if let direction = css["direction"] ?? attributes["direction"] ?? attributes["dir"] {
            switch direction {
            case "rtl", "ltr", "initial": properties["direction"] = direction
            default: properties["direction"] = inherited["direction"]
            }
        }
        let effect = css["vector-effect"] ?? attributes["vector-effect"]
        properties["vector-effect"] = effect == "inherit" ? inherited["vector-effect"] : effect
        for key in svgCompositingProperties + objectPlacementProperties {
            let value = css[key] ?? attributes[key]
            properties[key] = value?.lowercased() == "inherit" ? inherited[key] : value
        }
        switch properties["color"]?.lowercased() {
        case "currentcolor", "inherit", "unset", "revert", "revert-layer": properties["color"] = inherited["color"]
        case "initial": properties["color"] = "black"
        default: break
        }
        if let order = properties["paint-order"], order == "inherit" || order == "unset" || order == "revert" {
            properties["paint-order"] = inherited["paint-order"]
        } else if let order = properties["paint-order"], order != "initial", Vector.PaintOperation.order(order) == nil {
            properties["paint-order"] = inherited["paint-order"]
        }
        switch properties["shape-rendering"]?.lowercased() {
        case "auto", "optimizespeed", "crispedges", "geometricprecision": break
        case "initial": properties["shape-rendering"] = "auto"
        default: properties["shape-rendering"] = inherited["shape-rendering"]
        }
        if let value = properties["image-rendering"] {
            properties["image-rendering"] = EBookImageSampling.resolve(value)?.rawValue ?? inherited["image-rendering"]
        }
        if let events = properties["pointer-events"] {
            properties["pointer-events"] = SVGPointerEvents.resolve(events,
                inheriting: SVGPointerEvents.resolve(inherited["pointer-events"])).rawValue
        }
        if let visibility = properties["visibility"] {
            properties["visibility"] = svgVisibility(visibility, inheriting: svgVisibility(inherited["visibility"]))
                ? "visible" : "hidden"
        }
        for key in EBookSVGMarkers.properties + ["fill", "stroke"] {
            if properties[key] == "inherit" || properties[key] == "unset" { properties[key] = inherited[key] }
            if properties[key] == "initial" { properties[key] = key == "fill" ? "black" : "none" }
        }
        for key in ["fill-opacity", "stroke-opacity"] {
            switch properties[key]?.lowercased() {
            case "inherit", "unset": properties[key] = inherited[key]
            case "initial", "revert", "revert-layer": properties[key] = nil
            default: break
            }
        }
        return properties
    }

    /**
     * @brief 解析 CSS/SVG 不透明度属性值并钳制到 `[0, 1]` 区间。
     *
     * @param value 属性原始字符串；为 `nil` 时默认返回 `1`。
     * @param parent 当属性值为 `"inherit"` 时返回的父级不透明度。
     * @return 合法的归一化不透明度；语法无效时返回 `nil`。
     */
    static func svgOpacity(_ value: String?, inheriting parent: CGFloat) -> CGFloat? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return 1 }
        switch value.lowercased() {
        case "inherit": return parent
        case "none", "initial", "unset", "revert", "revert-layer": return 1
        default: return EBookCSSMeasurement.numberOrPercentage(value).map { min(1, max(0, $0)) }
        }
    }

    /**
     * @brief 判断 SVG 颜料属性值是否为颜料服务器引用（`url(...)`、`context-fill` 或 `context-stroke`）。
     *
     * @param value 填充或描边属性值。
     * @return 为颜料服务器引用时返回 `true`。
     */
    static func isSVGPaintReference(_ value: String?) -> Bool {
        guard let value else { return false }
        return value == "context-fill" || value == "context-stroke" || EBookCSS.address(in: value[...]) != nil
    }

    /**
     * @brief 检查 SVG 文本及其子元素（`<tspan>`、`<textPath>`、流文本块等）的属性组合是否受支持。
     *
     * @param element 待检查的 SVG 文本相关元素。
     * @param properties 合并后的 SVG 属性表。
     * @param geometryOnly 是否仅用于几何裁剪（如 `<clipPath>` 内部，无需校验填充/描边颜色）。
     * @return 所有坐标、旋转、基线及颜料属性均受支持时返回 `true`。
     */
    static func supportsSVGText(_ element: EBookChapter.Element, properties: [String: String], geometryOnly: Bool) -> Bool {
        let textRoot = EBookMarkup.svgTextRoots.contains(element.name)
        guard textRoot || ["tspan", "textpath", "a"].contains(element.name) || EBookMarkup.svgFlowBlocks.contains(element.name)
                || EBookMarkup.svgFlowSpans.contains(element.name),
              textRoot || ((properties["transform"] == nil || properties["transform"] == "none")
                                       && properties["display"] != "none"),
              svgCoordinates.allSatisfy({ key in
                  properties[key].map { value in
                      let list = textList(value)
                      return !list.isEmpty && list.allSatisfy { length(String($0), relative: 1) != nil }
                  } ?? true
              }),
              properties["rotate"].map({ value in
                  let list = textList(value)
                  return !list.isEmpty && list.allSatisfy { textAngle($0) != nil }
              }) ?? true,
              EBookTypography.supportsSVGBaseline(properties),
              properties["text-anchor"].map({ ["start", "middle", "end"].contains($0) }) ?? true else { return false }
        if geometryOnly { return true }
        func supportsPaint(_ value: String) -> Bool {
            let fallback = EBookCSS.address(in: value[...])?.rest.trimmingCharacters(in: .whitespacesAndNewlines)
            let paint = fallback ?? value
            if paint == "none" || paint == "context-fill" || paint == "context-stroke" || fallback == "" { return true }
            let value = EBookCSSColor.isCurrent(paint) ? properties["color"] ?? "black" : paint
            return EBookCSSColor.resolve(value) != nil
        }
        guard svgOpacity(properties["fill-opacity"], inheriting: 1) != nil,
              svgOpacity(properties["stroke-opacity"], inheriting: 1) != nil else { return false }
        return supportsPaint(properties["fill"] ?? "black") && supportsPaint(properties["stroke"] ?? "none")
    }

    /**
     * @brief 校验 SVG `<textPath>` 元素的属性及所引用路径元素的变换是否受支持。
     *
     * @param properties `<textPath>` 的合并属性字典。
     * @param chapter 所在章节。
     * @param css 章节样式表。
     * @param resources 可选的外部 SVG 资源集。
     * @return 支持该 `<textPath>` 时返回 `true`。
     */
    static func supportsSVGTextPath(_ properties: [String: String], in chapter: EBookChapter,
                                    css: EBookCSS, resources: EBookSVGResources? = nil) -> Bool {
        guard properties["method"].map({ $0 == "align" || $0 == "stretch" }) != false,
              properties["side"].map({ $0 == "left" || $0 == "right" }) != false,
              properties["startOffset"].map({ length($0, relative: 1) != nil }) != false else { return false }
        guard inlineTextPath(properties, em: 16) == nil,
              let source = textPathSource(properties["href"], in: chapter, css: css, resources: resources) else { return true }
        return supportsSVGTransform(source.element, style: source.properties)
    }

    /**
     * @brief 从元素的页内 `#fragment` 格式 `href` 属性中解码出片段标识符。
     *
     * @param element 目标元素。
     * @return 去除前缀 `#` 并进行百分号解码后的片段名；无效时返回 `nil`。
     */
    private static func svgFragment(_ element: EBookChapter.Element) -> String? {
        guard let href = element.attributes["href"], href.hasPrefix("#"), href.count > 1 else { return nil }
        return href.dropFirst().removingPercentEncoding
    }

    /**
     * @brief SVG `<use>` 元素解析后的引用目标描述。
     */
    private struct UseTarget {
        /// @brief 目标文档及片段的规范化引用地址。
        let reference: EBookReference
        /// @brief 被引用的目标 SVG 元素。
        let element: EBookChapter.Element
        /// @brief 若引用指向外部文档，则为该外部文档作用域；同文档引用时为 `nil`。
        let scope: EBookSVGResources.Scope?
    }

    /**
     * @brief 解析 `<use>` 元素的 `href` 引用目标，并拦截自引用祖先环路与非 SVG 目标。
     *
     * @param href `<use>` 元素的 `href` 属性值。
     * @param use 发起引用的 `<use>` 元素。
     * @param chapter 当前章节。
     * @param resources 可选的外部 SVG 文档资源表。
     * @return 解析成功的 `UseTarget`；无法解析、类型不支持或形成循环引用时返回 `nil`。
     */
    private static func useTarget(_ href: String?, from use: EBookChapter.Element, in chapter: EBookChapter,
                                  resources: EBookSVGResources?) -> UseTarget? {
        guard let href, !href.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let reference = EBookReference(href: href, from: chapter.reference.path) else { return nil }
        let scope: EBookSVGResources.Scope?
        if reference.path == chapter.reference.path { scope = nil }
        else {
            guard let document = try? resources?.document(for: reference) else { return nil }
            scope = document.scope
        }
        let document = scope?.chapter ?? chapter
        let element = if let fragment = reference.fragment { document.element(withFragment: fragment) }
            else { document.elements.first }
        guard let element, element.namespace == EBookMarkup.svgNamespace,
              svgShapeNames.contains(element.name) || EBookMarkup.svgTextRoots.contains(element.name)
                || ["svg", "symbol", "g", "a", "image", "use"].contains(element.name),
              scope != nil || !use.path.starts(with: element.path) else { return nil }
        return UseTarget(reference: reference, element: element, scope: scope)
    }

    /**
     * @brief `<textPath>` 或 `shape-inside` 通过 `href`/`url()` 引用的 SVG 矢量路径源元素。
     */
    private struct TextPathSource {
        /// @brief 被引用的 SVG 形状元素。
        let element: EBookChapter.Element
        /// @brief 该形状元素合并后的 SVG 属性表。
        let properties: [String: String]

        /// @brief 元素的变换是否来源于 CSS `transform` 声明（影响默认变换原点计算）。
        let authoredTransform: Bool

        /// @brief 作者在形状上通过 `pathLength` 声明的参考路径总长；未声明或非法时为 `nil`。
        var authorLength: CGFloat? {
            guard let value = properties["pathLength"] ?? properties["pathlength"],
                  let number = Double(value), number.isFinite, number > 0 else { return nil }
            return CGFloat(number)
        }
    }

    /**
     * @brief 在当前章节或外部 SVG 资源中解析 `<textPath>`/`shape-inside` 所引用的形状元素。
     *
     * @param href 目标引用地址字符串。
     * @param chapter 当前章节。
     * @param css 当前样式表。
     * @param resources 可选的外部 SVG 资源表。
     * @return 解析到的 `TextPathSource`；引用无效或目标不是 SVG 形状时返回 `nil`。
     */
    private static func textPathSource(_ href: String?, in chapter: EBookChapter, css: EBookCSS,
                                       resources: EBookSVGResources?) -> TextPathSource? {
        guard let href, let reference = EBookReference(href: href, from: chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        let source: EBookChapter
        let stylesheet: EBookCSS
        if reference.path == chapter.reference.path {
            source = chapter
            stylesheet = css
        } else {
            guard let document = try? resources?.document(for: reference) else { return nil }
            source = document.chapter
            stylesheet = document.stylesheet
        }
        guard let element = source.element(withFragment: fragment), element.namespace == EBookMarkup.svgNamespace,
              svgShapeNames.contains(element.name) else { return nil }
        let declarations = stylesheet.svgDeclarations(for: element)
        return TextPathSource(element: element, properties: svgProperties(element, css: declarations, inherited: [:]),
                              authoredTransform: declarations["transform"] != nil)
    }

    /**
     * @brief 从 `<textPath>` 的内联 `path` 属性构造文本路径对象。
     *
     * @param style `<textPath>` 的样式属性表。
     * @param em 当前字体字号（用于解析 `startOffset`）。
     * @return 构造成功的 `TextPath`；未提供内联路径或路径无效时返回 `nil`。
     */
    private static func inlineTextPath(_ style: [String: String], em: CGFloat) -> TextPath? {
        guard let data = style["path"], let outline = svgPath(data, markers: nil) else { return nil }
        return TextPath(path: outline, startOffset: style["startOffset"], authorLength: nil,
                        em: em, reversed: style["side"] == "right")
    }

    /**
     * @brief 解析简单 CSS/SVG 长度标量（支持无单位、`px`、`pt`、`em`、`rem` 与 `%`）。
     *
     * @param source 长度字符串。
     * @param relative 百分比参考基准值，默认为 `0`。
     * @param em `em` 单位基准字号，默认为 `16`。
     * @return 解析后的有限长度值（绝对值不超过 `32768`）；格式无效或越界时返回 `nil`。
     */
    public static func length(_ source: String?, relative: CGFloat = 0, em: CGFloat = 16) -> CGFloat? {
        guard let source else { return nil }
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let units: [(String, CGFloat)] = [("rem", 16), ("em", em), ("px", 1), ("pt", 4.0 / 3), ("%", relative / 100)]
        let unit = units.first { value.hasSuffix($0.0) }
        guard let number = Double(value.dropLast(unit?.0.count ?? 0)) else { return nil }
        let result = CGFloat(number) * (unit?.1 ?? 1)
        return result.isFinite && abs(result) <= 32_768 ? result : nil
    }

    /**
     * @brief 解析 SVG 几何属性长度，先尝试简单标量再回退到完整 CSS 表达式（如 `calc()`）。
     *
     * @param source 长度属性字符串。
     * @param relative 百分比参考基准值。
     * @param em 当前字体字号，默认为 `16`。
     * @return 解析后的长度值；无法解析或越界时返回 `nil`。
     */
    static func svgGeometryLength(_ source: String?, relative: CGFloat, em: CGFloat = 16) -> CGFloat? {
        if let scalar = length(source, relative: relative, em: em) { return scalar }
        guard let source, let measurement = EBookCSSMeasurement(source) else { return nil }
        let resolved = measurement.resolve(relative: relative, em: em)
        return abs(resolved) <= 32_768 ? resolved : nil
    }

    /**
     * @brief 将以空白或逗号分隔的数字列表解析为 `CGFloat` 数组（如 `<polygon>` 的 `points`）。
     *
     * @param source 原始数值列表字符串。
     * @return 解析出的所有有效数字数组。
     */
    private static func numbers(_ source: String) -> [CGFloat] {
        source.split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { length(String($0)) }
    }

    /**
     * @brief 按空白或逗号切分 SVG 文本坐标/旋转属性列表。
     *
     * @param value 属性原始字符串。
     * @return 切分后的子串数组；输入为 `nil` 时返回空数组。
     */
    private static func textList(_ value: String?) -> [Substring] {
        value?.split(whereSeparator: { $0.isWhitespace || $0 == "," }) ?? []
    }

    /**
     * @brief 将 SVG 文本 `rotate` 属性中的无单位度数解析为弧度值。
     *
     * @param value 度数子串。
     * @return 归一化到单圈内的弧度值；非法数字返回 `nil`。
     */
    private static func textAngle(_ value: Substring) -> CGFloat? {
        guard let degrees = Double(value), degrees.isFinite else { return nil }
        return CGFloat(degrees.truncatingRemainder(dividingBy: 360)) * .pi / 180
    }

    /**
     * @brief 解析 CSS/SVG 变换函数中的角度值（支持 `deg`、`rad`、`grad`、`turn` 及无单位度数）。
     *
     * @param value 角度标记子串。
     * @return 转换后的弧度值；格式无效时返回 `nil`。
     */
    static func transformAngle(_ value: Substring) -> CGFloat? {
        let token = value.lowercased()
        let units: [(String, Double)] = [("grad", 400), ("deg", 360), ("rad", 2 * .pi), ("turn", 1)]
        for (unit, turn) in units where token.hasSuffix(unit) {
            guard let angle = Double(token.dropLast(unit.count)), angle.isFinite else { return nil }
            return CGFloat(angle.truncatingRemainder(dividingBy: turn) / turn) * 2 * .pi
        }
        return textAngle(value)
    }

    /**
     * @brief 从 SVG 元素的 `viewBox` 属性中解析视口矩形。
     *
     * @param element 目标 SVG 元素。
     * @return 解析成功时返回 `viewBox` 矩形；缺失或语法无效时返回 `nil`。
     */
    public static func viewBox(_ element: EBookChapter.Element) -> CGRect? {
        (element.attributes["viewBox"] ?? element.attributes["viewbox"]).flatMap(viewBox)
    }

    /**
     * @brief 将由四个数值组成的 SVG `viewBox` 字符串解析为 `CGRect`。
     *
     * @param source `viewBox` 属性原始字符串（`minX minY width height`）。
     * @return 四个数值合法且宽高非负时返回对应矩形，否则返回 `nil`。
     */
    public static func viewBox(_ source: String) -> CGRect? {
        let parts = source.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        let values = parts.compactMap { part -> CGFloat? in
            guard let value = Double(part), value.isFinite, abs(value) <= 32_768 else { return nil }
            return CGFloat(value)
        }
        guard parts.count == 4, values.count == 4, values[2] >= 0, values[3] >= 0 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    /**
     * @brief 解析嵌套 `<svg>` 或 `<symbol>` 元素在父视口内的局部矩形区域。
     *
     * @param properties 元素的合并 SVG 属性表。
     * @param parent 父级 SVG 视口尺寸。
     * @return 合法的嵌套视口矩形；坐标无效或宽高为负时返回 `nil`。
     */
    private static func nestedViewport(_ properties: [String: String], in parent: CGSize) -> CGRect? {
        func coordinate(_ key: String, relative: CGFloat, fallback: CGFloat) -> CGFloat? {
            guard let value = properties[key], !["auto", "initial", "unset"].contains(value) else { return fallback }
            return svgGeometryLength(value, relative: relative)
        }
        guard let x = coordinate("x", relative: parent.width, fallback: 0),
              let y = coordinate("y", relative: parent.height, fallback: 0),
              let width = coordinate("width", relative: parent.width, fallback: parent.width),
              let height = coordinate("height", relative: parent.height, fallback: parent.height),
              width >= 0, height >= 0 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /**
     * @brief 结合 `<use>` 元素的宽高覆盖值与目标 `<svg>`/`<symbol>` 定义，计算实例化视口矩形。
     *
     * @param use `<use>` 元素的属性字典。
     * @param definition 被引用目标元素的自身属性字典。
     * @param parent 所在父级 SVG 视口尺寸。
     * @return 计算得到的实例化视口矩形；非法时返回 `nil`。
     */
    private static func useViewport(_ use: [String: String], for definition: [String: String], in parent: CGSize) -> CGRect? {
        var geometry = definition
        for axis in ["width", "height"] {
            if let value = use[axis], !["auto", "initial", "unset"].contains(value) { geometry[axis] = value }
        }
        return nestedViewport(geometry, in: parent)
    }

    /**
     * @brief 描述 SVG `viewBox` 映射到宿主视口矩形后的坐标边界与仿射变换。
     */
    private struct SVGViewport {
        /// @brief 生效的 `viewBox` 坐标系边界矩形。
        let bounds: CGRect
        /// @brief 将 `viewBox` 坐标映射到宿主视口坐标的仿射变换。
        let transform: CGAffineTransform

        /**
         * @brief 根据 SVG 元素属性及可选的外部 `<view>` 覆盖参数构造视口映射。
         *
         * @param element `<svg>`、`<symbol>` 或 `<marker>` 元素。
         * @param frame 元素在父空间中占据的目标视口矩形。
         * @param stretchesViewBox 是否忽略宽高比强制拉伸填满 `frame`。
         * @param view 可选的 SVG 视图参数覆盖。
         */
        init?(_ element: EBookChapter.Element, frame: CGRect, stretchesViewBox: Bool,
              view: EBookSVGResources.View? = nil) {
            var attributes = element.attributes
            if let ratio = view?.aspectRatio { attributes["preserveAspectRatio"] = ratio }
            self.init(view?.bounds ?? viewBox(element) ?? CGRect(origin: .zero, size: frame.size), frame: frame,
                      attributes: attributes, stretchesViewBox: stretchesViewBox, viewTransform: view?.transform ?? .identity)
        }

        /**
         * @brief 根据显式 `viewBox` 矩形、目标矩形与 `preserveAspectRatio` 属性计算坐标映射。
         *
         * @param box 源 `viewBox` 矩形。
         * @param frame 目标宿主矩形。
         * @param attributes 包含 `preserveAspectRatio` 的属性表。
         * @param stretchesViewBox 是否强制拉伸填满目标矩形，默认为 `false`。
         * @param viewTransform 额外前置的视图变换矩阵，默认为单位矩阵。
         */
        init?(_ box: CGRect, frame: CGRect, attributes: [String: String], stretchesViewBox: Bool = false,
              viewTransform: CGAffineTransform = .identity) {
            guard !box.isEmpty, !frame.isEmpty else { return nil }
            bounds = box
            let fitted = stretchesViewBox ? frame : fitSVG(box.size, into: frame, attributes: attributes)
            let x = fitted.width / box.width
            let y = fitted.height / box.height
            let tx = fitted.minX - box.minX * x
            let ty = fitted.minY - box.minY * y
            guard x.isFinite, y.isFinite, x > 0, y > 0, tx.isFinite, ty.isFinite else { return nil }
            transform = viewTransform.concatenating(CGAffineTransform(a: x, b: 0, c: 0, d: y, tx: tx, ty: ty))
        }
    }

    /**
     * @brief 依据 SVG `preserveAspectRatio` 规则将源尺寸适配并对齐到目标矩形内。
     *
     * @param source 源图形或 `viewBox` 的固有尺寸。
     * @param rect 目标容器矩形。
     * @param attributes 包含 `preserveAspectRatio` 的属性字典。
     * @return 适配并对齐后的目标绘制矩形。
     */
    private static func fitSVG(_ source: CGSize, into rect: CGRect, attributes: [String: String]) -> CGRect {
        let value = attributes["preserveAspectRatio"] ?? attributes["preserveaspectratio"] ?? ""
        let tokens = value.split(whereSeparator: \.isWhitespace).drop(while: { $0 == "defer" })
        let alignment = tokens.first ?? "xMidYMid"
        if alignment == "none" { return rect }
        let ratios = (rect.width / source.width, rect.height / source.height)
        let scale = tokens.dropFirst().first == "slice" ? max(ratios.0, ratios.1) : min(ratios.0, ratios.1)
        let size = CGSize(width: source.width * scale, height: source.height * scale)
        let x: CGFloat = alignment.hasPrefix("xMin") ? 0 : alignment.hasPrefix("xMax") ? 1 : 0.5
        let y: CGFloat = alignment.hasSuffix("YMin") ? 0 : alignment.hasSuffix("YMax") ? 1 : 0.5
        return CGRect(x: rect.minX + (rect.width - size.width) * x, y: rect.minY + (rect.height - size.height) * y,
                      width: size.width, height: size.height)
    }

    /**
     * @brief CSS `object-fit` 属性的适配模式枚举。
     */
    enum ObjectFit: String {
        /// @brief 拉伸填满整个内容框，不保持原始宽高比。
        case fill
        /// @brief 等比缩放以完整容纳于内容框内。
        case contain
        /// @brief 等比缩放以完全覆盖内容框（可能发生裁切）。
        case cover
        /// @brief 按固有尺寸绘制，不进行缩放。
        case none
        /// @brief 在 `none` 与 `contain` 中取较小尺寸。
        case scaleDown = "scale-down"

        /**
         * @brief 计算替换图像在给定内容框内的具体渲染尺寸。
         *
         * @param intrinsic 图像的固有尺寸与宽高比。
         * @param box 目标内容框矩形。
         * @param em 当前字体字号。
         * @param viewport 页面视口尺寸。
         * @return 计算出的渲染尺寸。
         */
        func size(of intrinsic: EBookImageIntrinsicSize, in box: CGRect, em: CGFloat, viewport: CGSize) -> CGSize {
            func resolve(_ size: EBookMaskImage.Size) -> CGSize {
                size.resolve(intrinsic: intrinsic, in: box, em: em, viewport: viewport, repeatX: .noRepeat, repeatY: .noRepeat)
            }
            switch self {
            case .fill: return box.size
            case .contain: return resolve(.contain)
            case .cover: return resolve(.cover)
            case .none: return resolve(.dimensions(nil, nil))
            case .scaleDown:
                let natural = resolve(.dimensions(nil, nil))
                let contained = resolve(.contain)
                return CGSize(width: min(natural.width, contained.width), height: min(natural.height, contained.height))
            }
        }
    }

    /**
     * @brief 根据 `object-fit` 与 `object-position` 计算替换图像在内容框内的最终放置矩形。
     *
     * @param intrinsic 图像固有尺寸信息。
     * @param box 元素内容框。
     * @param fit CSS `object-fit` 属性值。
     * @param position CSS `object-position` 属性值。
     * @param em 当前字体字号。
     * @param viewport 页面视口尺寸。
     * @param rightToLeft 当前元素是否处于从右到左排版方向。
     * @return 图像在元素坐标系中的最终绘制矩形。
     */
    private static func placeImage(_ intrinsic: EBookImageIntrinsicSize, in box: CGRect, fit: String?, position: String?,
                                   em: CGFloat, viewport: CGSize, rightToLeft: Bool) -> CGRect {
        guard !box.isEmpty else { return .zero }
        let mode = fit.flatMap { ObjectFit(rawValue: $0.lowercased()) } ?? .fill
        let size = mode.size(of: intrinsic, in: box, em: em, viewport: viewport)
        let alignment = position.flatMap { EBookMaskImage.Position.parse($0, forBasicShape: true) }
        let x = box.width - size.width
        let y = box.height - size.height
        let dx = alignment?.x.offset(freeSpace: x, em: em, viewport: viewport, rightToLeft: rightToLeft) ?? x / 2
        let dy = alignment?.y.offset(freeSpace: y, em: em, viewport: viewport, rightToLeft: rightToLeft) ?? y / 2
        return CGRect(x: box.minX + dx, y: box.minY + dy, width: size.width, height: size.height)
    }

    /**
     * @brief 封装固定版面页面合成期间所需的外部资源查询与范围映射回调集合。
     */
    private struct Resources {
        /// @brief 当前页面的根视口尺寸。
        let pageViewport: CGSize
        /// @brief 将章节源文本偏移范围映射到最终布局文本范围的闭包。
        var layoutRange: (Range<Int>) -> Range<Int>
        /// @brief 解析图像资源引用的闭包。
        let imageReference: (String, String) -> EBookReference?
        /// @brief 获取图像自然尺寸的闭包。
        let imageSize: (EBookReference) -> CGSize?
        /// @brief 生成缺失图像替代文本属性字符串的闭包。
        let alternativeText: (String, Int) -> NSAttributedString
        /// @brief 判断指定 SVG 图像是否具备固有宽高比的闭包。
        let svgImageHasAspectRatio: (EBookReference) -> Bool
        /// @brief 查询 SVG 图像固有尺寸描述的闭包。
        let svgIntrinsicSize: (EBookReference) -> EBookImageIntrinsicSize?
        /// @brief 旧式单图整页适配图像元素的 DOM 路径。
        let legacyPageImage: [Int]?
        /// @brief 需要额外记录边界的锚点元素 DOM 路径集合。
        let additionalAnchorPaths: Set<[Int]>
        /// @brief 需要聚合无障碍视觉边界的图形元素 DOM 路径集合。
        let accessibilityArtworkPaths: Set<[Int]>
        /// @brief 为外部 SVG 文档作用域获取裁剪文本排版器的闭包。
        let clipTextLayout: (EBookSVGResources.Scope) throws -> SVGTextLayout
        /// @brief 递减外部资源展开节点预算并在超限时抛错的闭包。
        let consumeResourceNode: () throws -> Void
        /// @brief 为外部 SVG 文档作用域获取或创建静态合成器的闭包。
        let resourceComposer: (EBookSVGResources.Scope) throws -> Composer

        /**
         * @brief 返回指定图像的固有尺寸描述，优先使用 SVG 固有尺寸，否则按自然像素尺寸构造。
         *
         * @param reference 目标图像资源引用。
         * @param natural 图像的自然尺寸。
         * @return 完整的 `EBookImageIntrinsicSize` 对象。
         */
        func intrinsicSize(of reference: EBookReference, natural: CGSize) -> EBookImageIntrinsicSize {
            svgIntrinsicSize(reference) ?? .init(width: natural.width, height: natural.height, ratio: natural.width / natural.height)
        }

        /**
         * @brief 判断指定元素是否需要记录图形锚点边界。
         *
         * @param element 目标章节元素。
         * @return 带有 `id` 或位于 `additionalAnchorPaths` 中时返回 `true`。
         */
        func recordsAnchor(for element: EBookChapter.Element) -> Bool {
            element.id != nil || additionalAnchorPaths.contains(element.path)
        }
    }

    /**
     * @brief 供 SVG `<textPath>` 与虚线度量使用的折线化曲线参数化表示。
     *
     * 将任意 `CGPath` 按精度阈值展平为连续线段，支持按弧长查询位置、切线角、子路径区间与平滑法向量标架。
     */
    fileprivate struct TextPath {
        /**
         * @brief 展平后的单条直线段及其累计弧长元数据。
         */
        private struct Segment {
            /// @brief 线段起点。
            let origin: CGPoint
            /// @brief 线段终点。
            let end: CGPoint
            /// @brief 从整条路径起点到本段终点的累计弧长。
            let upperBound: CGFloat
            /// @brief 当前线段的欧氏长度。
            let length: CGFloat
            /// @brief 所属子路径编号（从 1 开始）。
            let subpath: Int
        }

        /// @brief 按弧长递增排列的所有有效展平线段。
        private let segments: [Segment]
        /// @brief 各子路径编号到 `segments` 索引区间的映射。
        private let subpathSegments: [Int: Range<Int>]
        /// @brief 是否为单一闭合子路径（允许文字沿闭合路径环绕）。
        private let wraps: Bool
        /// @brief 是否按反向遍历路径（对应 `side="right"`）。
        private let reversed: Bool
        /// @brief `startOffset` 解析后的起始弧长偏移量。
        private let offset: CGFloat

        /**
         * @brief 展平指定路径并计算弧长索引与起始偏移，构造文本路径对象。
         *
         * @param path 原始矢量路径。
         * @param startOffset 可选的 `startOffset` 属性值（支持百分比或长度）。
         * @param authorLength 可选的作者声明 `pathLength`，用于缩放绝对长度偏移。
         * @param em 当前字体字号。
         * @param reversed 是否反转路径方向。
         */
        init?(path: CGPath, startOffset: String?, authorLength: CGFloat?, em: CGFloat, reversed: Bool) {
            var segments: [Segment] = []
            var current = CGPoint.zero
            var start = CGPoint.zero
            var total: CGFloat = 0
            var subpaths = 0
            var closed = false
            func add(_ point: CGPoint) {
                let length = hypot(point.x - current.x, point.y - current.y)
                if length.isFinite, length > 0 {
                    total += length
                    segments.append(.init(origin: current, end: point, upperBound: total, length: length, subpath: subpaths))
                }
                current = point
            }
            path.flattened(threshold: 0.025).applyWithBlock { raw in
                let element = raw.pointee
                switch element.type {
                case .moveToPoint:
                    start = element.points[0]
                    current = start
                    subpaths += 1
                    closed = false
                case .addLineToPoint: add(element.points[0])
                case .closeSubpath:
                    add(start)
                    closed = true
                default: break
                }
            }
            guard total.isFinite, total > 0 else { return nil }
            let value = startOffset?.trimmingCharacters(in: .whitespacesAndNewlines)
            let offset = if value?.hasSuffix("%") == true {
                (EBookFixedPage.length(value, relative: 1) ?? 0) * total
            } else {
                (EBookFixedPage.length(value, em: em) ?? 0) * (authorLength.map { total / $0 } ?? 1)
            }
            guard offset.isFinite else { return nil }
            self.segments = segments
            var subpathSegments: [Int: Range<Int>] = [:]
            for (index, segment) in segments.enumerated() {
                subpathSegments[segment.subpath] = (subpathSegments[segment.subpath]?.lowerBound ?? index)..<(index + 1)
            }
            self.subpathSegments = subpathSegments
            self.wraps = subpaths == 1 && closed
            self.reversed = reversed
            self.offset = offset
        }

        /// @brief 按当前方向遍历完整个路径后的终点坐标（供 `<textPath>` 结束后的后续文本续接使用）。
        var end: CGPoint {
            reversed ? segments[0].origin : segments[segments.count - 1].end
        }

        /// @brief 路径展平后的总弧长。
        var length: CGFloat { segments[segments.count - 1].upperBound }

        /**
         * @brief 采样指定内联步进距离处路径上的点与切线方向角。
         *
         * @param advance 相对起始偏移的内联步进距离。
         * @param anchor 当前文本块的 `text-anchor` 比例（0、0.5 或 1），用于闭合路径越界判定。
         * @return 路径上的采样坐标与切线角度（弧度）；超出路径有效范围时返回 `nil`。
         */
        func position(at advance: CGFloat, anchor: CGFloat) -> (point: CGPoint, angle: CGFloat)? {
            guard let distance = distance(at: advance, anchor: anchor) else { return nil }
            let segment = segments[segmentIndex(at: distance, in: segments.indices)]
            let unit = tangent(segment)
            return (point(at: distance, on: segment, tangent: unit), reversed ? atan2(-unit.y, -unit.x) : atan2(unit.y, unit.x))
        }

        /**
         * @brief 将逻辑内联步进转换为沿正向线段数组的实际弧长，处理闭合环绕与反向遍历。
         *
         * @param advance 内联步进距离。
         * @param anchor 文本锚点比例。
         * @return 落在 `[0, length]` 内的弧长；越界或非有限值时返回 `nil`。
         */
        private func distance(at advance: CGFloat, anchor: CGFloat) -> CGFloat? {
            var distance = offset + advance
            guard distance.isFinite else { return nil }
            if wraps {
                guard advance >= -anchor * length, advance <= (1 - anchor) * length else { return nil }
                distance = distance.truncatingRemainder(dividingBy: length)
                if distance < 0 { distance += length }
            } else if distance < 0 || distance > length { return nil }
            return reversed ? length - distance : distance
        }

        /**
         * @brief 在指定线段索引区间内通过二分查找定位包含给定弧长的线段索引。
         *
         * @param distance 目标累计弧长。
         * @param range 候选线段索引范围。
         * @return 匹配的线段下标。
         */
        private func segmentIndex(at distance: CGFloat, in range: Range<Int>) -> Int {
            var low = range.lowerBound
            var high = range.upperBound - 1
            while low < high {
                let mid = (low + high) / 2
                if distance >= segments[mid].upperBound { low = mid + 1 }
                else { high = mid }
            }
            return low
        }

        /**
         * @brief 计算单条线段的单位方向切向量。
         *
         * @param segment 目标线段。
         * @return 单位切向量。
         */
        private func tangent(_ segment: Segment) -> CGPoint {
            .init(x: (segment.end.x - segment.origin.x) / segment.length,
                  y: (segment.end.y - segment.origin.y) / segment.length)
        }

        /**
         * @brief 在指定线段上按累计弧长线性插值求坐标点。
         *
         * @param distance 累计弧长。
         * @param segment 目标线段。
         * @param tangent 该线段的单位切向量。
         * @return 线段上对应的坐标点。
         */
        private func point(at distance: CGFloat, on segment: Segment, tangent: CGPoint) -> CGPoint {
            let along = distance - segment.upperBound + segment.length
            return CGPoint(x: segment.origin.x + along * tangent.x, y: segment.origin.y + along * tangent.y)
        }

        /**
         * @brief 查询指定步进位置所在子路径的线段索引区间。
         *
         * @param advance 内联步进距离。
         * @param anchor 文本锚点比例。
         * @return 子路径对应的线段索引范围；越界时返回 `nil`。
         */
        func subpath(at advance: CGFloat, anchor: CGFloat) -> Range<Int>? {
            guard let distance = distance(at: advance, anchor: anchor) else { return nil }
            let index = segmentIndex(at: distance, in: segments.indices)
            return subpathSegments[segments[index].subpath]
        }

        /**
         * @brief 计算指定子路径上某弧长处的点及顶点平滑插值后的单位法向量标架（用于 `method="stretch"` 字形弯曲）。
         *
         * @param advance 内联步进距离。
         * @param subpath 目标子路径的线段索引区间。
         * @return 曲线上的基点与对应单位法向量。
         */
        func frame(at advance: CGFloat, in subpath: Range<Int>) -> (point: CGPoint, normal: CGPoint) {
            var distance = offset + advance
            if wraps {
                distance = distance.truncatingRemainder(dividingBy: length)
                if distance < 0 { distance += length }
            }
            if reversed { distance = length - distance }
            let index = segmentIndex(at: distance, in: subpath)
            let segment = segments[index]
            let unit = tangent(segment)
            // Interpolating the normals at vertices gives both contours the same join.
            func vertexTangent(nextTo neighbor: Int, wrapTo endpoint: Int) -> CGPoint {
                let other: CGPoint
                if subpath.contains(neighbor) { other = tangent(segments[neighbor]) }
                else if wraps { other = tangent(segments[endpoint]) }
                else { return unit }
                let x = other.x + unit.x
                let y = other.y + unit.y
                let magnitude = hypot(x, y)
                return magnitude > 1e-6 ? CGPoint(x: x / magnitude, y: y / magnitude) : unit
            }
            let from = vertexTangent(nextTo: index - 1, wrapTo: subpath.upperBound - 1)
            let to = vertexTangent(nextTo: index + 1, wrapTo: subpath.lowerBound)
            let progress = min(1, max(0, 1 - (segment.upperBound - distance) / segment.length))
            let x = from.x + (to.x - from.x) * progress
            let y = from.y + (to.y - from.y) * progress
            let magnitude = hypot(x, y)
            let direction: CGFloat = reversed ? -1 : 1
            let normal = magnitude > 1e-6 ? CGPoint(x: -y * direction / magnitude, y: x * direction / magnitude)
                : CGPoint(x: -unit.y * direction, y: unit.x * direction)
            return (point(at: distance, on: segment, tangent: unit), normal)
        }
    }

    /**
     * @brief 沿 `<textPath method="stretch">` 曲线弯曲字形路径并支持逆向命中坐标还原的非线性变形器。
     */
    struct TextWarp {
        /// @brief 目标参数化文本路径。
        fileprivate let path: TextPath
        /// @brief 当前字素簇绑定的子路径线段索引范围。
        fileprivate let subpath: Range<Int>
        /// @brief 将原始字形或单元格坐标转换到条带空间（x 为弧长步进，y 为法向偏移）的矩阵。
        fileprivate let stripTransform: CGAffineTransform
        /// @brief 将曲线空间映射到页面坐标系的仿射变换。
        fileprivate let pageTransform: CGAffineTransform
        /// @brief 该簇在条带空间中覆盖的弧长步进闭区间。
        fileprivate let advanceBounds: ClosedRange<CGFloat>
        /// Midpoint of the SVG text chunk, shared by its searchable PDF cells.
        fileprivate let readingAdvance: CGFloat

        /**
         * @brief 返回附加给定页面级仿射变换后的新 `TextWarp` 实例。
         *
         * @param transform 需右乘到页面变换上的仿射矩阵。
         * @return 更新页面变换后的 `TextWarp`。
         */
        func transformed(by transform: CGAffineTransform) -> TextWarp {
            TextWarp(path: path, subpath: subpath, stripTransform: stripTransform,
                     pageTransform: pageTransform.concatenating(transform), advanceBounds: advanceBounds, readingAdvance: readingAdvance)
        }

        /**
         * @brief 将条带空间中的一点沿路径法向投影并变换到页面坐标系。
         *
         * @param point 条带空间坐标（`x` 为沿路径步进，`y` 为垂直基线法向距离）。
         * @return 页面坐标系下的投影点。
         */
        private func project(_ point: CGPoint) -> CGPoint {
            let sample = path.frame(at: point.x, in: subpath)
            return CGPoint(x: sample.point.x + sample.normal.x * point.y,
                           y: sample.point.y + sample.normal.y * point.y).applying(pageTransform)
        }

        /// PDFKit splits a word when its text direction changes between glyphs.
        /// Use the chunk tangent to choose a common reading axis. Each text cell
        /// retains its own warped center and projected advance, while the visible
        /// glyph is still drawn from the fully warped outline.
        func textTransform(for cell: CGRect) -> CGAffineTransform {
            let center = CGPoint(x: cell.midX, y: cell.midY)
            let strip = center.applying(stripTransform)
            let n = path.frame(at: strip.x, in: subpath).normal
            let axes = CGAffineTransform(a: n.y, b: -n.x, c: n.x, d: n.y, tx: 0, ty: 0)
            let map = stripTransform.concatenating(axes).concatenating(pageTransform)
            let point = project(strip)
            let reference = path.frame(at: readingAdvance, in: subpath).normal
            let tangent = CGSize(width: reference.y, height: -reference.x).applying(pageTransform)
            // On tight turns a cell can be perpendicular to the chunk. Use
            // its local axis there instead of collapsing the PDF text matrix.
            var vertical = abs(tangent.height) > abs(tangent.width)
            if abs(vertical ? map.b : map.a) < abs(vertical ? map.a : map.b) / 2 {
                vertical.toggle()
            }
            let height = hypot(map.c, map.d)
            let aligned = CGAffineTransform(a: vertical ? 0 : map.a, b: vertical ? map.b : 0,
                                            c: vertical ? copysign(height, map.c) : 0,
                                            d: vertical ? 0 : copysign(height, map.d),
                                            tx: point.x, ty: point.y)
            return aligned.translatedBy(x: -center.x, y: -center.y)
        }

        /**
         * @brief 将原始矢量路径（字形轮廓或单元格矩形）按曲线法向自适应细分并弯曲为页面空间路径。
         *
         * @param source 原始未变形的 `CGPath`。
         * @return 弯曲后的页面空间 `CGPath`。
         */
        func outline(_ source: CGPath) -> CGPath {
            let result = CGMutablePath()
            var previous = CGPoint.zero
            var first = CGPoint.zero
            // Flatten before warping and subdivide straight edges when the curve bends them.
            func append(from start: CGPoint, _ mappedStart: CGPoint, to end: CGPoint, _ mappedEnd: CGPoint, depth: Int) {
                let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
                let projected = project(mid)
                let error = hypot(projected.x - (mappedStart.x + mappedEnd.x) / 2, projected.y - (mappedStart.y + mappedEnd.y) / 2)
                if depth < 8, (abs(end.x - start.x) > 6 || error > 0.08) {
                    append(from: start, mappedStart, to: mid, projected, depth: depth + 1)
                    append(from: mid, projected, to: end, mappedEnd, depth: depth + 1)
                } else {
                    result.addLine(to: mappedEnd)
                }
            }
            source.flattened(threshold: 0.04).applyWithBlock { raw in
                switch raw.pointee.type {
                case .moveToPoint:
                    first = raw.pointee.points[0].applying(stripTransform)
                    previous = first
                    result.move(to: project(first))
                case .addLineToPoint:
                    let end = raw.pointee.points[0].applying(stripTransform)
                    append(from: previous, project(previous), to: end, project(end), depth: 0)
                    previous = end
                case .closeSubpath:
                    append(from: previous, project(previous), to: first, project(first), depth: 0)
                    result.closeSubpath()
                    previous = first
                default: break
                }
            }
            return result
        }

        /**
         * @brief 将页面空间中的指针点近似反投影回变形前的文本局部坐标系，用于文本选中与光标定位。
         *
         * @param pagePoint 页面坐标系中的查询点。
         * @return 近似还原后的源文本局部坐标点。
         */
        func sourcePoint(at pagePoint: CGPoint) -> CGPoint {
            let point = pagePoint.applying(pageTransform.inverted())
            let lower = advanceBounds.lowerBound
            let upper = advanceBounds.upperBound
            let steps = Int(min(64, max(1, ceil((upper - lower) / 2))))
            let interval = (upper - lower) / CGFloat(steps)
            var best = lower
            var bestError = CGFloat.infinity
            var from = path.frame(at: lower, in: subpath).point
            for index in 0..<steps {
                let start = lower + CGFloat(index) * interval
                let to = path.frame(at: start + interval, in: subpath).point
                let x = to.x - from.x
                let y = to.y - from.y
                let squared = x * x + y * y
                let fraction = squared > 0 ? min(1, max(0, ((point.x - from.x) * x + (point.y - from.y) * y) / squared)) : 0
                let error = hypot(point.x - from.x - fraction * x, point.y - from.y - fraction * y)
                if error < bestError {
                    best = start + fraction * interval
                    bestError = error
                }
                from = to
            }
            let sample = path.frame(at: best, in: subpath)
            let across = (point.x - sample.point.x) * sample.normal.x + (point.y - sample.point.y) * sample.normal.y
            return CGPoint(x: best, y: across).applying(stripTransform.inverted())
        }
    }

    /**
     * @brief 收集 SVG 容器或元素子树填充与描边几何的累加器，用于计算 `transform-box: fill-box/stroke-box`。
     */
    private final class SVGObjectGeometry {
        /// @brief 是否在遍历过程中同步累积描边轮廓路径。
        let includesStroke: Bool
        /// @brief 累积的填充几何路径。
        let fill = CGMutablePath()
        /// @brief 累积的描边几何路径。
        let stroke = CGMutablePath()

        /**
         * @brief 创建几何收集器实例。
         *
         * @param includesStroke 是否需要计算并记录描边边界。
         */
        init(includesStroke: Bool) { self.includesStroke = includesStroke }

        /**
         * @brief 返回累积几何的外包矩形；无任何有效路径时返回 `.zero`。
         *
         * @param includingStroke 返回的外包矩形是否合并描边边界。
         * @return 填充框或填充与描边的联合外包矩形。
         */
        func bounds(includingStroke: Bool) -> CGRect {
            let fillBox = fill.boundingBoxOfPath
            let box = includingStroke ? fillBox.union(stroke.boundingBoxOfPath) : fillBox
            return box.isNull ? .zero : box
        }
    }

    /**
     * @brief 固定版面 HTML 盒模型与 SVG 场景树的递归合成器。
     *
     * 负责将 DOM 元素及级联样式转化为分阶段绘制图层，涵盖块级/行内/Flex/Grid/表格布局，
     * 以及 SVG 形状、文本、`<use>` 实例化、标记、图案、裁剪、蒙版与滤镜。
     */
    private struct Composer {
        /// @brief 为标记（marker）解析 `context-fill`/`context-stroke` 宿主颜料的回调类型。
        private typealias ContextPaint = (String, CGRect, CGFloat, Set<EBookReference>) throws -> Vector.Paint.Source?

        /**
         * @brief `<use>` 引用实例化时的上下文状态，用于在影子子树中传递祖先、自定义属性与跨文档颜料作用域。
         */
        private struct UseInstance {
            /// @brief 被引用目标根元素的 DOM 路径。
            let root: [Int]
            /// @brief 从文档根到 `<use>` 宿主（含其自身）的祖先元素与样式声明链。
            var ancestors: [EBookTypography.SVGAncestor]
            /// @brief 若目标为 `<svg>` 或 `<symbol>`，由 `<use>` 确定的覆盖视口矩形。
            var frame: CGRect?
            /// @brief 宿主 `<use>` 是否声明了 `vector-effect: non-scaling-stroke`。
            var nonScalingStroke: Bool
            /// @brief 跨文档引用时，占位 `url(...)` 令牌到原始文档颜料作用域的映射表。
            var paintScopes: [String: PaintScope]
            /// @brief 从 `<use>` 宿主继承下来的 CSS 自定义变量表。
            let variables: EBookCSS.Variables
            /// @brief 可选的实例覆盖路径数据（`d` 属性）。
            var pathData: String? = nil
        }

        /**
         * @brief 记录跨文档继承的 SVG 颜料字符串及其所属源文档合成器。
         */
        private struct PaintScope {
            /// @brief 原始 CSS/SVG 颜料属性值。
            let value: String
            /// @brief 解析该颜料地址所使用的源文档合成器。
            let composer: Composer
        }

        /// @brief 当前文档的 SVG 文本排版引擎。
        let textLayout: SVGTextLayout
        /// @brief 当前文档的级联样式表。
        var css: EBookCSS { textLayout.css }
        /// @brief 当前文档的布局属性字符串。
        var text: NSAttributedString { textLayout.text }
        /// @brief 当前章节源文本字符串。
        var source: NSString { textLayout.source }
        /// @brief 当前文档正文对应的 `CTFramesetter`。
        #if !EBOOK_HB_ONLY
        var setter: CTFramesetter { textLayout.setter }
        #endif
        var hb: EBookHBText? { textLayout.hb }

        private func textContent(_ range: Range<Int>, _ rect: CGRect, _ mode: EBookWritingMode) throws -> Content {
            guard let hb else { return .text(range, rect, mode) }
            return .inlineText(try EBookLayout.hbLines(hb, range: range, rect: rect, mode: mode), rect)
        }
        /// @brief 父元素路径到直接子元素列表的索引映射。
        let children: [[Int]: [EBookChapter.Element]]
        /// @brief 当前合成器对应页面的逻辑尺寸。
        let size: CGSize
        /// @brief SVG 渐变资源解析器。
        let gradients: EBookSVGGradients
        /// @brief SVG 图案资源解析器。
        let patterns: EBookSVGPatterns
        /// @brief SVG 路径标记资源解析器。
        let markers: EBookSVGMarkers
        /// @brief SVG/CSS 裁剪路径解析器。
        let clips: EBookSVGClips
        /// @brief SVG/CSS 蒙版解析器。
        let masks: EBookSVGMasks
        /// @brief SVG/CSS 滤镜解析器。
        let filters: EBookSVGFilters
        /// @brief 是否处于静态外部资源合成模式（忽略交互链接与外部图像加载）。
        let staticResource: Bool
        /// @brief 可选的根 SVG 视图（`<view>` 或 `#svgView`）覆盖参数。
        var rootView: EBookSVGResources.View? = nil

        /**
         * @brief 判断指定元素或其任意后代是否需要建立独立固定版面布局盒（或隐藏/不可见子树）。
         *
         * @param element 待检查的章节元素。
         * @return 元素自身或后代拥有独立盒、被隐藏或不可见时返回 `true`。
         */
        private func ownsBox(_ element: EBookChapter.Element) -> Bool {
            let style = css.declarations(for: element)
            if ownsFixedBox(element, style: style) || style["display"] == "none" || style["visibility"] == "hidden" { return true }
            return children[element.path, default: []].contains(where: ownsBox)
        }

        /**
         * @brief 沿祖先链向下计算指定元素的有效字号（`em`）与前景色（`currentColor`），供滤镜、阴影与边框使用。
         *
         * @param element 目标章节元素。
         * @return 解析得到的字号与可选前景色。
         */
        private func filterStyle(for element: EBookChapter.Element) -> (em: CGFloat, color: CGColor?) {
            var em: CGFloat = 16
            var foreground: CGColor?
            for depth in 0...element.path.count {
                guard let ancestor = textLayout.chapter.element(at: Array(element.path.prefix(depth))) else { continue }
                let style = css.declarations(for: ancestor)
                if let size = length(style["font-size"] ?? ancestor.attributes["font-size"], relative: em, em: em), size > 0 {
                    em = size
                }
                if let color = EBookCSSColor.resolve(style["color"] ?? ancestor.attributes["color"]) {
                    foreground = color
                }
            }
            return (em, foreground)
        }

        /**
         * @brief 按 CSS 层叠绘制阶段分组的图层批次，用于在同一层叠上下文内按规范排序合并。
         */
        struct BoxPaint {
            /**
             * @brief CSS 层叠上下文内的绘制阶段分类。
             */
            enum Phase {
                /// @brief 传播至画布底层的背景阶段（如 `<body>` 传播给 `<html>`）。
                case canvas
                /// @brief 普通非定位盒的背景与边框阶段。
                case background
                /// @brief 普通文档流内容阶段。
                case content
                /// @brief 定位或建立层叠上下文的元素阶段，携带整数 `z-index`。
                case positioned(Int)

                /// @brief 用于稳定排序的二元优先级键（阶段序号与 `z-index`）。
                var order: (Int, Int) {
                    switch self {
                    case .canvas: (0, 0)
                    case .positioned(let z) where z < 0: (1, z)
                    case .background: (2, 0)
                    case .content: (3, 0)
                    case .positioned(let z): (4, z)
                    }
                }

                /// @brief 当前阶段是否属于定位/层叠元素阶段。
                var isPositioned: Bool {
                    if case .positioned = self { return true }
                    return false
                }

                /// @brief 当前阶段是否属于画布背景阶段。
                var isCanvas: Bool {
                    if case .canvas = self { return true }
                    return false
                }
            }

            /// @brief 该图层批次所属的绘制阶段。
            let phase: Phase
            /// @brief 该阶段包含的有序绘制图层列表。
            var layers: [Layer]

            /**
             * @brief 按 CSS 绘制顺序对多个阶段批次进行稳定排序并展平为最终图层数组。
             *
             * @param groups 待排序的绘制阶段批次列表。
             * @return 按绘制顺序展平后的图层数组。
             */
            static func inPaintOrder(_ groups: [Self]) -> [Layer] {
                groups.enumerated().sorted {
                    let left = $0.element.phase.order
                    let right = $1.element.phase.order
                    return (left.0, left.1, $0.offset) < (right.0, right.1, $1.offset)
                }.flatMap(\.element.layers)
            }
        }

        /**
         * @brief 记录盒模型首行与末行基线到行顶边（line-over edge）的距离，供行内基线对齐使用。
         */
        fileprivate struct BoxBaselines {
            /// @brief 首行基线距离；无基线时为 `nil`。
            var first: CGFloat?
            /// @brief 末行基线距离；无基线时为 `nil`。
            var last: CGFloat?

            /**
             * @brief 将子盒基线按偏移量累加合并到当前基线记录中。
             *
             * @param baselines 子盒上报的首末基线。
             * @param shift 子盒行顶边相对于当前盒行顶边的偏移距离，默认为 `0`。
             */
            mutating func append(_ baselines: Self, shiftedBy shift: CGFloat = 0) {
                if first == nil, let baseline = baselines.first { first = baseline + shift }
                if let baseline = baselines.last { last = baseline + shift }
            }
        }

        /**
         * @brief 标记内联 Grid 测量阶段各物理轴是否允许展开自动重复轨道（`auto-fill`/`auto-fit`）。
         */
        fileprivate struct GridRepeatAxes {
            /// @brief 水平轴是否具备确定尺寸以展开重复轨道。
            var width: Bool
            /// @brief 垂直轴是否具备确定尺寸以展开重复轨道。
            var height: Bool
        }

        /**
         * @brief 单个 HTML 盒模型排版后的尺寸、分阶段图层与基线结果。
         */
        struct BoxLayout {
            /// @brief 盒在父级常规流中所占的外边距框尺寸（绝对/固定定位时为 `.zero`）。
            let flowSize: CGSize
            /// @brief 按绘制阶段归类的图层批次列表。
            let paint: [BoxPaint]
            /// @brief 盒本身的边框盒（border-box）尺寸。
            let boxSize: CGSize
            /// @brief 从盒的行顶边（line-over edge）到其源文本首末基线的距离。
            fileprivate var baselines = BoxBaselines()

            /// @brief 常规流占用高度的便捷访问器。
            var height: CGFloat { flowSize.height }
            /// @brief 将各绘制阶段按规范排序展平后的图层列表。
            var layers: [Layer] { BoxPaint.inPaintOrder(paint) }
        }

        /**
         * @brief 描述 `position: fixed` 后代所使用的固定包含块矩形、裁切框与宿主 DOM 路径。
         */
        struct FixedBlock {
            /// @brief 固定包含块的定位参考矩形。
            let rect: CGRect
            /// @brief 固定包含块生效的裁切矩形。
            let clip: CGRect
            /// @brief 建立该固定包含块的元素 DOM 路径。
            let path: [Int]
        }

        /**
         * @brief 由 Flex、Grid 或行内原子布局容器分配给子项的约束尺寸与确定性上下文。
         */
        struct FlexAllocation {
            /// @brief 分配给子盒的物理宽度；未强制指定时为 `nil`。
            let width: CGFloat?
            /// @brief 分配给子盒的物理高度；未强制指定时为 `nil`。
            let height: CGFloat?
            /// @brief 百分比长度解析所使用的参考尺寸。
            let reference: CGSize
            /// @brief 参考宽度是否明确确定（影响子盒百分比宽度解析）。
            let widthDefinite: Bool
            /// @brief 参考高度是否明确确定（影响子盒百分比高度解析）。
            let heightDefinite: Bool
            /// @brief 内联 Grid 透传的各轴自动重复轨道允许标志。
            fileprivate var gridRepeatAxes: GridRepeatAxes? = nil
        }

        /**
         * @brief 对单个 HTML/SVG 宿主元素执行完整的 CSS 盒模型测量、定位、子内容排版与绘制。
         *
         * 支持常规流、相对/绝对/固定定位、横竖排书写模式、Flex、Grid、表格、行内原子对象、
         * 替换图像与内嵌 `<svg>`，以及背景、圆角、阴影、边框、滤镜、裁剪、蒙版与 2D 变换。
         *
         * @param element 待排版的章节元素。
         * @param flow 当前常规流可用区域矩形。
         * @param containing 绝对定位所使用的包含块矩形。
         * @param inheritedClip 从祖先继承的矩形裁切区。
         * @param inherited 从祖先继承的超链接目标。
         * @param resources 外部资源与范围映射回调集。
         * @param parentOpacity 父级继承的不透明度，默认为 `1`。
         * @param cellBlockSize 作为表格单元格排版时由行高分配的块向尺寸；非单元格时为 `nil`。
         * @param cellInsets 表格单元格的边框内缩量。
         * @param measureOnly 为 `true` 时仅测量尺寸与基线，不生成实际绘制图层。
         * @param embeddedRoot 是否作为 `<foreignObject>` 根容器排版。
         * @param parentMode 父容器的书写模式。
         * @param fixedBlock 当前生效的 `fixed` 定位包含块描述。
         * @param allocation 由 Flex/Grid/行内容器分配的尺寸覆盖上下文。
         * @param reportsInlineBaseline 是否计算并向上返回首末文本基线。
         * @return 排版完成后的 `BoxLayout` 结果。
         * @throws 任务取消或资源超限时抛出错误。
         */
        func box(_ element: EBookChapter.Element, flow: CGRect, containing: CGRect, clip inheritedClip: CGRect,
                 link inherited: EBookChapter.Link?, resources: Resources, parentOpacity: CGFloat = 1,
                 cellBlockSize: CGFloat? = nil, cellInsets: EBookTableBorders.Insets = .init(), measureOnly: Bool = false,
                 embeddedRoot: Bool = false, parentMode: EBookWritingMode = .horizontal,
                 fixedBlock: FixedBlock? = nil, allocation: FlexAllocation? = nil,
                 reportsInlineBaseline: Bool = false) throws -> BoxLayout {
            try Task.checkCancellation()
            let declarations = css.svgDeclarations(for: element)
            let style = embeddedRoot ? [:] : declarations
            let hidden = element.name != "svg" && style["visibility"] == "hidden"
            guard style["display"] != "none", allocation != nil || !hidden else {
                return BoxLayout(flowSize: .zero, paint: [], boxSize: .zero)
            }
            let transformValue = element.name != "svg" ? EBookFixedPage.transformValue(style) : nil
            let svgHost = element.name == "svg"
            let authoredMode = EBookWritingMode.authored(EBookWritingMode.cssValue(in: declarations)) ?? parentMode
            let mode: EBookWritingMode = svgHost ? .horizontal : authoredMode
            let vertical = mode != .horizontal
            let verticalSizing = authoredMode != .horizontal
            let inVerticalCell = cellBlockSize != nil && parentMode != .horizontal
            let flexContainer = ["flex", "-webkit-flex", "inline-flex", "-webkit-inline-flex"].contains(style["display"] ?? "")
            let gridContainer = EBookGridLayout.Display(style["display"]) != nil
            let fillsPage = element.name == "html" || element.name == "body" || embeddedRoot
            let opacity = svgOpacity(style["opacity"] ?? (svgHost ? element.attributes["opacity"] : nil),
                                     inheriting: parentOpacity) ?? 1
            let appliesCSSFilter = element.name != "svg" && filters.applies(style["filter"])
            let position = style["position"]?.lowercased()
            let fixed = cellBlockSize == nil && position == "fixed"
            let absolute = fixed || (cellBlockSize == nil && position == "absolute")
            let relative = position == "relative"
            let fixedBlock = fixedBlock ?? FixedBlock(rect: containing, clip: inheritedClip, path: element.path)
            let base = fixed ? fixedBlock.rect : absolute ? containing
                : allocation.map { CGRect(origin: flow.origin, size: $0.reference) } ?? flow
            let projectedClip = fixed ? fixedBlock.clip : inheritedClip
            let link = element.link ?? inherited
            let em: CGFloat
            let start = resources.layoutRange(element.range).lowerBound
            if start < text.length,
               let value = EBookFont.read(text, at: start) {
                em = value.size
            } else { em = 16 }
            let margin = edges("margin", style: cellBlockSize == nil && allocation == nil ? style : [:], width: base.width, em: em)
            let table = element.name == "table" && !flexContainer && !gridContainer ? EBookTable(element: element, children: children) : nil
            let tableBorders = table.map { table in
                let collapses = inheritedTableProperty("border-collapse", at: element, style: style) == "collapse"
                let spacing = (inheritedTableProperty("border-spacing", at: element, style: style) ?? element.attributes["cellspacing"] ?? "")
                    .split(whereSeparator: \.isWhitespace).map { max(0, length(String($0), em: em) ?? 0) }
                let axes = EBookTableAxes(mode: mode, rightToLeft: clips.rightToLeft(element, style: style))
                return EBookTableBorders(table: table, children: children, css: css, collapses: collapses, axes: axes,
                    spacing: CGSize(width: spacing.first ?? 0, height: spacing.dropFirst().first ?? spacing.first ?? 0),
                    typography: filterStyle(for:))
            }
            let borders: [EBookBoxBorder.Side: EBookBoxBorder] = if table == nil && cellBlockSize == nil {
                EBookBoxBorder.resolve(style) { filterStyle(for: element) }
            } else { [:] }
            let insets = tableBorders?.tableInsets ?? (cellBlockSize == nil ? EBookBoxBorder.insets(for: borders) : cellInsets)
            let padding = edges("padding", style: tableBorders?.collapses == true ? [:] : style, width: base.width, em: em)
            let contentInsets = EBookTableBorders.Insets(top: padding.top + insets.top, right: padding.right + insets.right,
                                                             bottom: padding.bottom + insets.bottom, left: padding.left + insets.left)
            func boxLength(_ value: String?, relative: CGFloat) -> CGFloat? {
                guard let value else { return nil }
                return length(value, relative: relative, em: em)
                    ?? EBookCSSMeasurement(value, allowsViewportUnits: true)?.resolve(relative: relative, em: em, viewport: size)
            }
            func inset(_ property: String, relative: CGFloat) -> CGFloat? {
                boxLength(css.nonInheritedValue(style[property], for: property, at: element), relative: relative)
            }
            let left = inset("left", relative: base.width)
            let right = inset("right", relative: base.width)
            let top = inset("top", relative: base.height)
            let bottom = inset("bottom", relative: base.height)
            let intrinsic = element.image.flatMap(resources.imageSize) ?? (element.name == "svg" ? viewBox(element)?.size : nil)
            let objectFit = css.nonInheritedValue(style["object-fit"], for: "object-fit", at: element)
            let objectPosition = css.nonInheritedValue(style["object-position"], for: "object-position", at: element)
            let positionsObject = objectFit != nil || objectPosition != nil
            let alternative = element.name == "img" && intrinsic == nil
                ? element.attributes["alt"].flatMap(Self.normalizedLabel).map { resources.alternativeText($0, element.range.lowerBound) }
                : nil
            let widthValue = style["width"] ?? style[verticalSizing ? "block-size" : "inline-size"] ?? element.attributes["width"]
            let heightValue = style["height"] ?? style[verticalSizing ? "inline-size" : "block-size"] ?? element.attributes["height"]
            let width = embeddedRoot || (allocation?.widthDefinite == false && widthValue?.contains("%") == true)
                ? nil : boxLength(widthValue, relative: base.width)
            let height = embeddedRoot || (allocation?.heightDefinite == false && heightValue?.contains("%") == true)
                ? nil : boxLength(heightValue, relative: base.height)
            let insetWidth = contentInsets.left + contentInsets.right
            let insetHeight = contentInsets.top + contentInsets.bottom
            let borderBox = style["box-sizing"] == "border-box"
            let maxWidth = max(0, base.width - (left ?? 0) - (right ?? 0) - margin.left - margin.right)
            let maxHeight = max(0, base.height - (top ?? 0) - (bottom ?? 0) - margin.top - margin.bottom)
            let columnSpacing = (tableBorders?.spacing.width ?? 0) * CGFloat((table?.columnCount ?? 0) + 1)
            let inlineInsets = vertical ? insetHeight : insetWidth
            let columns: [CGFloat]?
            if let table, let tableBorders {
                let inlineSize = vertical ? height : width
                let stretch = vertical && absolute && top != nil && bottom != nil ? maxHeight : nil
                let outer = inlineSize.map { $0 + (borderBox ? 0 : inlineInsets) } ?? stretch
                let authored = outer.map { max(0, $0 - columnSpacing - inlineInsets) }
                let available = authored ?? max(0, (vertical ? maxHeight : maxWidth) - inlineInsets - columnSpacing)
                columns = try EBookTableLayout.columnEdges(for: table, text: text, css: css, available: available,
                                                             fitColumn: false, fixed: true, vertical: vertical, authoredWidth: authored,
                                                             inlineSpacing: vertical ? tableBorders.spacing.width : 0, hb: hb,
                                                             layoutRange: resources.layoutRange, mediaWidth: {
                    tableMediaExtent(in: $0, vertical: vertical, resources: resources)
                }) { cell in
                    let cellStyle = css.declarations(for: cell.element)
                    let padding = edges("padding", style: cellStyle, width: vertical ? maxWidth : available, em: em)
                    let borders = tableBorders.insets(for: cell)
                    return vertical ? padding.top + padding.bottom + borders.top + borders.bottom
                        : padding.left + padding.right + borders.left + borders.right
                }
            } else { columns = nil }
            let tableInlineSize = columns?.last.map { $0 + columnSpacing + inlineInsets }
            let provisionalWidth = if let allocated = allocation?.width { max(insetWidth, allocated) }
                else if cellBlockSize != nil { flow.width }
                else if let tableInlineSize, !vertical { tableInlineSize }
                else if let width { max(insetWidth, width + (borderBox ? 0 : insetWidth)) }
                else if let intrinsic {
                    height.map { max(0, $0 - (borderBox ? insetHeight : 0)) * intrinsic.width / intrinsic.height }
                        .map { $0 + insetWidth } ?? intrinsic.width + insetWidth
                } else { max(insetWidth, maxWidth) }
            let inferredHeight = intrinsic.map { max(0, provisionalWidth - insetWidth) * $0.height / $0.width }
            let alternativeHeight = try alternative.map { value in
                if let hb {
                    let body = try EBookHBText(value, embedded: [], mode: .horizontal, resources: hb.fonts)
                    return ceil(try body.measure(0..<value.length, extent: provisionalWidth - insetWidth).height) + insetHeight
                }
                #if !EBOOK_HB_ONLY
                let setter = CTFramesetterCreateWithAttributedString(value)
                let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                    CGSize(width: max(0, provisionalWidth - insetWidth), height: CGFloat.greatestFiniteMagnitude), nil)
                return ceil(measured.height) + insetHeight
                #else
                throw PublicationReadError.resourceLimit
                #endif
            }
            let allocatedHeight = allocation?.height.map { max(insetHeight, $0) }
            let declaredHeight = height.map { max(insetHeight, $0 + (borderBox ? 0 : insetHeight)) }
            let naturalImageHeight = inferredHeight.map { $0 + insetHeight }
            let positionedHeight: CGFloat? = if absolute, let top, let bottom {
                max(0, base.height - top - bottom - margin.top - margin.bottom)
            } else { nil }
            let requiredHeight: CGFloat? = allocatedHeight ?? (vertical ? tableInlineSize : nil) ?? declaredHeight
                ?? naturalImageHeight ?? positionedHeight ?? alternativeHeight
            let verticalTable = vertical && columns != nil
            let fitsVerticalText = vertical && !verticalTable && !fillsPage && cellBlockSize == nil
                && allocation?.width == nil && width == nil && intrinsic == nil
                && !(absolute && left != nil && right != nil)
            let establishesFixedBlock = transformValue != nil || (appliesCSSFilter && element.name != "html")
            let needsUsedHeight = (establishesFixedBlock && (requiredHeight == nil || table != nil || cellBlockSize != nil))
                || (fixed && bottom != nil && top == nil && requiredHeight == nil)
                || ((flexContainer || gridContainer) && requiredHeight == nil && ["hidden", "clip"].contains(style["overflow"] ?? ""))
                || (gridContainer && (absolute || relative) && requiredHeight == nil)
            let measurement = if !measureOnly, verticalTable || fitsVerticalText || needsUsedHeight {
                try box(element, flow: flow, containing: containing, clip: inheritedClip, link: inherited,
                        resources: resources, parentOpacity: parentOpacity, cellBlockSize: cellBlockSize,
                        cellInsets: cellInsets, measureOnly: true, embeddedRoot: embeddedRoot, parentMode: parentMode,
                        fixedBlock: fixedBlock, allocation: allocation).boxSize
            } else { nil as CGSize? }
            let outerWidth = (verticalTable && allocation?.width == nil) || fitsVerticalText ? (measurement?.width ?? provisionalWidth) : provisionalWidth
            let widthForText = max(0, outerWidth - insetWidth)
            let staticBox = fixed ? flow : base
            let startX = parentMode == .verticalRightToLeft && allocation == nil
                ? staticBox.maxX - margin.right - outerWidth : staticBox.minX + margin.left
            let x = if absolute, let left { base.minX + margin.left + left }
                else if absolute, let right { base.maxX - margin.right - outerWidth - right }
                else { startX + (relative ? left ?? -(right ?? 0) : 0) }
            let usedHeight = measurement?.height ?? requiredHeight
            let transformedHeight = transformValue != nil && !measureOnly ? usedHeight : nil
            let y = if absolute, let top { base.minY + margin.top + top }
                else if absolute, let bottom { base.maxY - margin.bottom - bottom - (usedHeight ?? 0) }
                else { staticBox.minY + margin.top + (relative ? top ?? -(bottom ?? 0) : 0) }
            let availableHeight = if inVerticalCell { flow.height }
                else if verticalTable { requiredHeight ?? maxHeight }
                else if vertical, let cellBlockSize, cellBlockSize > 0 { max(cellBlockSize, requiredHeight ?? 0) }
                else if cellBlockSize != nil || table != nil { max(base.maxY - y, size.height) }
                else if vertical { max(0, requiredHeight ?? (base.maxY - y - margin.bottom)) }
                else { max(0, requiredHeight ?? max(base.maxY - y, size.height)) }
            let frame = CGRect(x: x, y: y, width: outerWidth, height: availableHeight)
            let contentFrame = CGRect(x: x + contentInsets.left, y: y + contentInsets.top, width: widthForText,
                                      height: max(0, availableHeight - insetHeight))
            let transformedBox = transformedHeight.map { CGRect(x: x, y: y, width: outerWidth, height: $0) }
            let transform: CGAffineTransform?
            let clip: CGRect
            if let transformValue, let transformedBox {
                let content = CGRect(x: contentFrame.minX, y: contentFrame.minY, width: widthForText,
                                     height: max(0, transformedBox.height - insetHeight))
                let matrix = htmlTransform(transformValue, style: style, border: transformedBox, content: content,
                                           em: filterStyle(for: element).em, viewport: size)
                let determinant = matrix.map { $0.a * $0.d - $0.b * $0.c } ?? 0
                guard let matrix, determinant.isFinite, determinant != 0 else {
                    let extent = absolute ? .zero : CGSize(width: outerWidth + margin.left + margin.right,
                                                           height: transformedBox.height + margin.top + margin.bottom)
                    return BoxLayout(flowSize: extent, paint: [], boxSize: transformedBox.size)
                }
                transform = matrix
                // Lay out in author coordinates. The embedded layer applies the exact inherited clip after projection.
                clip = projectedClip.isEmpty ? .null : projectedClip.applying(matrix.inverted())
            } else {
                transform = nil
                clip = projectedClip
            }
            let clipsOverflow = style["overflow"] == "hidden" || style["overflow"] == "clip"
            let positioningFrame = if (establishesFixedBlock || flexContainer || gridContainer), let usedHeight {
                CGRect(x: x, y: y, width: outerWidth, height: usedHeight)
            } else { frame }
            let paddingFrame = insets.inset(positioningFrame)
            let drawingClip = clipsOverflow ? clip.intersection(paddingFrame) : clip
            let measureOnly = measureOnly || hidden || (clip.isEmpty && fixedBlock.clip.isEmpty)
            let establishesContainingBlock = absolute || relative || establishesFixedBlock
            let nextContaining = establishesContainingBlock ? paddingFrame : containing
            let nextFixedBlock = establishesFixedBlock ? FixedBlock(rect: paddingFrame, clip: drawingClip, path: element.path) : fixedBlock
            var contents: [BoxPaint] = []
            func appendContent(_ layers: [Layer]) {
                if !layers.isEmpty { contents.append(BoxPaint(phase: .content, layers: layers)) }
            }
            var used = CGSize.zero
            var baselines = BoxBaselines()
            var tableGrid: CGRect?
            let describesArtwork = resources.accessibilityArtworkPaths.contains(element.path)
            if let reference = element.image, let intrinsic {
                let frame = !positionsObject && resources.legacyPageImage == element.path
                    ? fitSVG(intrinsic, into: CGRect(origin: .zero, size: size), attributes: [:]) : contentFrame
                if !positionsObject {
                    var layer = Layer(content: .image(reference, frame), clip: drawingClip, link: link)
                    layer.pointerRegion = .content
                    if describesArtwork { layer.accessibilityArtworkPaths.append(element.path) }
                    appendContent([layer])
                }
                used = frame.size
            } else if let alternative {
                if measureOnly {
                    used = contentFrame.size
                } else if var layer = try alternativeLayer(alternative, rect: contentFrame, clip: drawingClip, link: link) {
                    if describesArtwork { layer.accessibilityArtworkPaths.append(element.path) }
                    appendContent([layer])
                    used = contentFrame.size
                }
            } else if element.name == "svg" {
                if !measureOnly {
                    try appendContent(svg(element, in: contentFrame, clip: drawingClip, link: link, resources: resources,
                                          parentOpacity: parentOpacity, compositedByBox: true))
                }
                used = contentFrame.size
            } else if let table, let columns, let tableBorders {
                let block = verticalTable ? width.map { $0 + (borderBox ? 0 : insetWidth) }
                    ?? (absolute && left != nil && right != nil ? maxWidth : 0) : (requiredHeight ?? 0)
                let result = try tableBox(table, borders: tableBorders, columns: columns, frame: contentFrame, insets: contentInsets,
                                          minimumBlock: max(0, block - (verticalTable ? insetWidth : insetHeight)),
                                          containing: nextContaining, fixedBlock: nextFixedBlock, clip: drawingClip,
                                          link: link, resources: resources, opacity: opacity, measureOnly: measureOnly)
                used = result.size
                contents = result.paint
                if verticalTable { tableGrid = result.grid }
            } else if flexContainer {
                var flexFrame = contentFrame
                if fillsPage, requiredHeight == nil { flexFrame.size.height = max(0, paddingFrame.maxY - contentFrame.minY) }
                let result = try flexBox(element, style: style, frame: flexFrame, widthDefinite: !fitsVerticalText,
                                         heightDefinite: requiredHeight != nil || fillsPage || vertical,
                                         containing: nextContaining, fixedBlock: nextFixedBlock, clip: drawingClip,
                                         link: link, resources: resources, mode: mode, em: em, opacity: opacity, measureOnly: measureOnly)
                used = result.flowSize
                contents = result.paint
            } else if gridContainer, let result = try gridBox(element, style: style, frame: contentFrame,
                    widthDefinite: !fitsVerticalText, heightDefinite: requiredHeight != nil || fillsPage || vertical,
                    containing: nextContaining, ownsContaining: establishesContainingBlock, fixedBlock: nextFixedBlock, clip: drawingClip,
                    link: link, resources: resources, mode: mode, em: em, opacity: opacity, measureOnly: measureOnly,
                    reportsInlineBaseline: reportsInlineBaseline, repeatAxes: allocation?.gridRepeatAxes) {
                used = result.flowSize
                contents = result.paint
                baselines.append(result.baselines, shiftedBy: vertical ? contentInsets.right : contentInsets.top)
            } else {
                var offset = element.range.lowerBound
                func remaining() -> CGRect {
                    switch mode {
                    case .horizontal:
                        return CGRect(x: contentFrame.minX, y: contentFrame.minY + used.height,
                                      width: contentFrame.width, height: max(0, contentFrame.height - used.height))
                    case .verticalRightToLeft:
                        return CGRect(x: contentFrame.minX, y: contentFrame.minY,
                                      width: max(0, contentFrame.width - used.width), height: contentFrame.height)
                    case .verticalLeftToRight:
                        return CGRect(x: contentFrame.minX + used.width, y: contentFrame.minY,
                                      width: max(0, contentFrame.width - used.width), height: contentFrame.height)
                    }
                }
                func advance(_ extent: CGSize) {
                    if vertical {
                        used.width += extent.width
                        used.height = max(used.height, extent.height)
                    } else {
                        used.height += extent.height
                        used.width = max(used.width, extent.width)
                    }
                }
                func addText(until limit: Int) throws {
                    let available = remaining()
                    guard offset < limit, !available.isEmpty else { return }
                    var first = offset
                    while first < limit, source.character(at: first) == 0x0a { first += 1 }
                    guard first < limit else { return }
                    let range = resources.layoutRange(first..<limit)
                    guard !range.isEmpty else { return }
                    let rect: CGRect
                    let extent: CGSize
                    if let hb {
                        let rows = try EBookLayout.hbLines(hb, range: range, rect: available, mode: mode)
                        guard !rows.isEmpty else { return }
                        let occupied = rows.reduce(CGRect.null) { $0.union($1.bounds) }
                        if vertical {
                            let used = mode == .verticalRightToLeft ? available.maxX - occupied.minX : occupied.maxX - available.minX
                            let width = min(available.width, max(1, ceil(used) + 1))
                            rect = CGRect(x: mode == .verticalRightToLeft ? available.maxX - width : available.minX,
                                          y: available.minY, width: width, height: available.height)
                            extent = CGSize(width: width, height: min(available.height, ceil(occupied.maxY - available.minY)))
                        } else {
                            let height = min(available.height, ceil(occupied.maxY - available.minY) + 1)
                            rect = CGRect(origin: available.origin, size: CGSize(width: available.width, height: height))
                            extent = inVerticalCell && measureOnly
                                ? CGSize(width: min(rect.width, ceil(occupied.width) + 1), height: height) : rect.size
                        }
                        if reportsInlineBaseline {
                            func distance(_ line: EBookLayout.Line) -> CGFloat {
                                vertical ? x + outerWidth - line.baseline.x : line.baseline.y - y
                            }
                            baselines.append(.init(first: rows.first.map(distance), last: rows.last.map(distance)))
                        }
                        if !measureOnly { appendContent([Layer(content: .inlineText(rows, rect), clip: drawingClip, link: link)]) }
                        advance(extent)
                        return
                    }
                    #if !EBOOK_HB_ONLY
                    if vertical {
                        let text = EBookFixedPage.textFrame(range, in: available, mode: mode, height: size.height, using: setter)
                        let lines = CTFrameGetLines(text) as! [CTLine]
                        guard !lines.isEmpty else { return }
                        var origins = [CGPoint](repeating: .zero, count: lines.count)
                        CTFrameGetLineOrigins(text, CFRange(), &origins)
                        let rects = zip(lines, origins).map { line, origin in
                            let baseline = CGPoint(x: origin.x, y: available.height - origin.y)
                            return EBookLayout.makeLine(line, baseline: baseline, mode: mode).bounds
                        }
                        if reportsInlineBaseline {
                            let lineOver = x + outerWidth - available.minX
                            baselines.append(.init(first: origins.first.map { lineOver - $0.x },
                                                   last: origins.last.map { lineOver - $0.x }))
                        }
                        let widthUsed = mode == .verticalRightToLeft ? available.width - (rects.map(\.minX).min() ?? 0)
                            : (rects.map(\.maxX).max() ?? 0)
                        let width = min(available.width, max(1, ceil(widthUsed) + 1))
                        rect = CGRect(x: mode == .verticalRightToLeft ? available.maxX - width : available.minX,
                                      y: available.minY, width: width, height: available.height)
                        extent = CGSize(width: width, height: min(available.height, ceil(rects.map(\.maxY).max() ?? 0)))
                    } else {
                        let rangeCF = CFRange(location: range.lowerBound, length: range.count)
                        let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, rangeCF, nil, available.size, nil)
                        guard measured.height.isFinite, measured.height > 0 else { return }
                        rect = CGRect(origin: available.origin, size: CGSize(width: available.width,
                                                              height: min(available.height, ceil(measured.height) + 1)))
                        extent = inVerticalCell && measureOnly
                            ? CGSize(width: min(rect.width, ceil(measured.width) + 1), height: rect.height) : rect.size
                    }
                    if reportsInlineBaseline, mode == .horizontal {
                        let frame = EBookFixedPage.textFrame(range, in: rect, mode: mode, height: size.height, using: setter)
                        let count = CFArrayGetCount(CTFrameGetLines(frame))
                        if count > 0 {
                            var firstOrigin = CGPoint.zero
                            var lastOrigin = CGPoint.zero
                            CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 1), &firstOrigin)
                            CTFrameGetLineOrigins(frame, CFRange(location: count - 1, length: 1), &lastOrigin)
                            let lineOver = rect.maxY - y
                            baselines.append(.init(first: lineOver - firstOrigin.y, last: lineOver - lastOrigin.y))
                        }
                    }
                    if !measureOnly { appendContent([Layer(content: try textContent(range, rect, mode), clip: drawingClip, link: link)]) }
                    advance(extent)
                    #endif
                }
                var pending: [InlineChild] = []
                func addBlock(_ child: InlineChild) throws {
                    try addText(until: child.element.range.lowerBound)
                    offset = max(offset, child.element.range.upperBound)
                    let flow = remaining()
                    let result = try self.box(child.element, flow: flow, containing: nextContaining, clip: drawingClip, link: child.link,
                                         resources: resources, parentOpacity: opacity, measureOnly: measureOnly, parentMode: mode,
                                         fixedBlock: nextFixedBlock, reportsInlineBaseline: reportsInlineBaseline)
                    if !measureOnly { contents += result.paint }
                    let childMode = EBookWritingMode.authored(EBookWritingMode.cssValue(in: child.style)) ?? mode
                    if reportsInlineBaseline, (mode == .horizontal) == (childMode == .horizontal),
                       !["absolute", "fixed"].contains(child.style["position"] ?? ""), result.baselines.first != nil {
                        let edge = edges("margin", style: child.style, width: flow.width, em: filterStyle(for: child.element).em)
                        let childOver = mode == .verticalRightToLeft ? flow.maxX - edge.right
                            : flow.minX + edge.left + result.boxSize.width
                        baselines.append(result.baselines,
                                         shiftedBy: vertical ? x + outerWidth - childOver : flow.minY + edge.top - y)
                    }
                    advance(result.flowSize)
                }
                func flush(until limit: Int) throws {
                    guard !pending.isEmpty else { try addText(until: limit); return }
                    let textEnd = max(offset, limit)
                    var first = offset
                    while first < textEnd, source.character(at: first) == 0x0a { first += 1 }
                    var prose = false
                    var cursor = first
                    for child in pending {
                        if cursor < child.element.range.lowerBound,
                           !source.substring(with: NSRange(cursor..<child.element.range.lowerBound)).allSatisfy(\.isWhitespace) {
                            prose = true
                        }
                        cursor = max(cursor, child.element.range.upperBound)
                    }
                    if cursor < textEnd, !source.substring(with: NSRange(cursor..<textEnd)).allSatisfy(\.isWhitespace) {
                        prose = true
                    }
                    if (prose || pending.contains(where: \.explicit)), !remaining().isEmpty {
                        let flow = remaining()
                        let layout = try layoutInline(pending, sourceRange: first..<textEnd, owner: element, in: flow, mode: mode,
                            widthDefinite: !fitsVerticalText, heightDefinite: requiredHeight != nil || vertical,
                            containing: nextContaining, fixedBlock: nextFixedBlock,
                            clip: drawingClip, link: link, resources: resources, opacity: opacity, measureOnly: measureOnly)
                        if !measureOnly { contents += layout.paint }
                        if reportsInlineBaseline {
                            baselines.append(layout.baselines, shiftedBy: vertical ? x + outerWidth - flow.maxX : flow.minY - y)
                        }
                        advance(layout.flowSize)
                    } else {
                        for child in pending { try addBlock(child) }
                        try addText(until: limit)
                    }
                    pending.removeAll(keepingCapacity: true)
                }
                for child in flowChildren(of: element, inheritedLink: link, resources: resources) {
                    if child.isAtomic {
                        pending.append(child)
                    } else {
                        if !pending.isEmpty {
                            try flush(until: child.element.range.lowerBound)
                            offset = max(offset, child.element.range.lowerBound)
                        }
                        try addBlock(child)
                    }
                }
                try flush(until: element.range.upperBound)
            }
            let naturalHeight = vertical && cellBlockSize == nil ? availableHeight
                : max(fillsPage ? base.maxY - y - margin.bottom : 0, used.height + insetHeight)
            let boxHeight = if inVerticalCell { flow.height }
                else if cellBlockSize != nil || table != nil { max(requiredHeight ?? 0, cellBlockSize ?? 0, naturalHeight) }
                else { requiredHeight ?? naturalHeight }
            let boxWidth = if allocation?.width != nil { outerWidth }
                else if verticalTable { used.width + insetWidth }
                else if inVerticalCell, cellBlockSize == 0 {
                    max(used.width + insetWidth, width.map { $0 + (borderBox ? 0 : insetWidth) } ?? 0)
                } else if fitsVerticalText && measureOnly { min(outerWidth, max(insetWidth, used.width + insetWidth)) }
                else { outerWidth }
            let boxSize = CGSize(width: boxWidth, height: boxHeight)
            let flowExtent = absolute ? .zero : CGSize(width: margin.left + boxWidth + margin.right,
                                                       height: margin.top + boxHeight + margin.bottom)
            if measureOnly { return BoxLayout(flowSize: flowExtent, paint: [], boxSize: boxSize, baselines: baselines) }
            let rect = CGRect(x: x, y: y, width: outerWidth, height: boxHeight)
            let paddingBox = insets.inset(rect)
            let contentBox = contentInsets.inset(rect)
            let fittedImage = positionsObject && element.image != nil && intrinsic != nil
            if positionsObject, let reference = element.image, let intrinsic {
                let placed = placeImage(resources.intrinsicSize(of: reference, natural: intrinsic), in: contentBox,
                                         fit: objectFit, position: objectPosition, em: em, viewport: resources.pageViewport,
                                         rightToLeft: clips.rightToLeft(element, style: style))
                var layer = Layer(content: .image(reference, placed), clip: drawingClip.intersection(contentBox), link: link)
                layer.pointerRegion = .content
                if resources.recordsAnchor(for: element) { layer.anchorPaths.append(element.path) }
                if describesArtwork { layer.accessibilityArtworkPaths.append(element.path) }
                appendContent([layer])
            }
            let surface = BoxSurface(rect: rect, paddingBox: paddingBox, contentBox: contentBox, paddingFrame: paddingFrame,
                                     tableGrid: tableGrid, isTable: table != nil, isCell: cellBlockSize != nil,
                                     insets: insets, contentInsets: contentInsets,
                                     margin: .init(top: margin.top, right: margin.right, bottom: margin.bottom, left: margin.left),
                                     borders: borders,
                                     clipsOverflow: clipsOverflow)
            let paint = try paintBox(element, style: style, surface: surface, clip: clip, projectedClip: projectedClip,
                                     drawingClip: drawingClip, resources: resources, link: link, opacity: opacity,
                                     em: em, isPositioned: absolute || relative, isAllocated: allocation != nil,
                                     svgHost: svgHost, embeddedRoot: embeddedRoot, fittedImage: fittedImage,
                                     appliesCSSFilter: appliesCSSFilter, transform: transform, fixed: fixed,
                                     fixedPath: fixedBlock.path, contents: &contents)
            return BoxLayout(flowSize: flowExtent, paint: paint, boxSize: boxSize, baselines: baselines)
        }

        /**
         * @brief 封装单个盒模型用于背景、边框、阴影与溢出裁切绘制的各层几何框参数。
         */
        private struct BoxSurface {
            /// @brief 盒的边框盒（border-box）矩形。
            let rect: CGRect
            /// @brief 盒的内边距盒（padding-box）矩形。
            let paddingBox: CGRect
            /// @brief 盒的内容盒（content-box）矩形。
            let contentBox: CGRect
            /// @brief 布局定位阶段使用的内边距框，用于判断内容是否超出需按最终内边距框裁切。
            let paddingFrame: CGRect
            /// @brief 竖排表格网格体的实际外框（用于修正表格背景绘制区域）。
            let tableGrid: CGRect?
            /// @brief 当前元素是否为表格容器。
            let isTable: Bool
            /// @brief 当前元素是否为表格单元格。
            let isCell: Bool
            /// @brief 边框厚度内缩量。
            let insets: EBookBoxInsets
            /// @brief 边框与内边距之和的总内缩量。
            let contentInsets: EBookBoxInsets
            /// @brief 盒的四边外边距。
            let margin: EBookBoxInsets
            /// @brief 各边解析后的边框样式字典。
            let borders: [EBookBoxBorder.Side: EBookBoxBorder]
            /// @brief 盒是否声明了 `overflow: hidden` 或 `overflow: clip`。
            let clipsOverflow: Bool
        }

        /**
         * @brief 为已排版完成的盒模型生成背景、盒阴影、边框、溢出裁切、蒙版、滤镜、裁剪路径与层叠上下文包裹图层。
         *
         * @param element 目标章节元素。
         * @param style 生效的样式声明字典。
         * @param surface 盒的几何表面参数集合。
         * @param clip 当前局部坐标系中的绘制裁切矩形。
         * @param projectedClip 变换前的父空间投影裁切矩形。
         * @param drawingClip 结合溢出裁切后的子内容裁切矩形。
         * @param resources 外部资源回调集合。
         * @param link 当前生效的超链接目标。
         * @param opacity 盒的不透明度。
         * @param em 当前字体字号。
         * @param isPositioned 盒是否为绝对或相对定位。
         * @param isAllocated 盒是否由 Flex/Grid/行内容器显式分配尺寸。
         * @param svgHost 当前盒是否为内嵌 `<svg>` 宿主。
         * @param embeddedRoot 当前盒是否为 `<foreignObject>` 根元素。
         * @param fittedImage 是否已通过 `object-fit`/`object-position` 单独生成图像图层。
         * @param appliesCSSFilter 是否应用了 CSS 滤镜效果。
         * @param transform 可选的 2D CSS 仿射变换矩阵。
         * @param fixed 当前盒是否为 `position: fixed`。
         * @param fixedPath 所属固定包含块的 DOM 路径。
         * @param contents 子内容绘制批次数组（可能被施加溢出裁切）。
         * @return 组合装饰、内容与合成组后的分阶段绘制批次列表。
         * @throws 解析蒙版、滤镜或裁剪路径失败或任务取消时抛出错误。
         */
        private func paintBox(_ element: EBookChapter.Element, style: [String: String], surface: BoxSurface,
                              clip: CGRect, projectedClip: CGRect, drawingClip: CGRect, resources: Resources,
                              link: EBookChapter.Link?, opacity: CGFloat, em: CGFloat, isPositioned: Bool,
                              isAllocated: Bool, svgHost: Bool, embeddedRoot: Bool, fittedImage: Bool,
                              appliesCSSFilter: Bool, transform: CGAffineTransform?, fixed: Bool, fixedPath: [Int],
                              contents: inout [BoxPaint]) throws -> [BoxPaint] {
            let rect = surface.rect
            let paddingBox = surface.paddingBox
            let contentBox = surface.contentBox
            let cornerStyle = !surface.isTable && !surface.isCell ? style : [:]
            let corners = EBookBoxCorners(style: cornerStyle, size: rect.size,
                coordinates: .init(pageViewport: size, em: em, rightToLeft: false))
            func geometry(dx: CGFloat = 0, dy: CGFloat = 0) -> EBookMaskImage.Geometry {
                .html(border: rect.offsetBy(dx: dx, dy: dy), padding: paddingBox.offsetBy(dx: dx, dy: dy),
                      content: contentBox.offsetBy(dx: dx, dy: dy), corners: corners)
            }
            let box = geometry()
            let backgroundBox = surface.tableGrid.map { grid in
                EBookMaskImage.Geometry.html(border: grid, padding: surface.insets.inset(grid),
                    content: surface.contentInsets.inset(grid), corners: corners)
            } ?? box
            let zIndex = isPositioned || isAllocated ? css.nonInheritedValue(style["z-index"], for: "z-index", at: element).flatMap { Int($0) } : nil
            let mix = style["mix-blend-mode"] ?? (svgHost ? element.attributes["mix-blend-mode"] : nil)
            let isolationValue = style["isolation"] ?? (svgHost ? element.attributes["isolation"] : nil)
            let blend = EBookCSS.blendMode(css.nonInheritedValue(mix, for: "mix-blend-mode", at: element)) ?? .normal
            let isolation = css.nonInheritedValue(isolationValue, for: "isolation", at: element)
            let svgTransform = style["transform"] ?? element.attributes["transform"]
            let hasTransform = transform != nil || (svgHost && svgTransform != nil && svgTransform != "none")
            let isolates = isolation?.lowercased() == "isolate" || zIndex != nil || hasTransform || fixed
            let hasClippingEffect = ["clip-path", "mask-image"].contains { key in
                style[key].map { !["none", "initial", "unset", "revert", "revert-layer"].contains($0.lowercased()) } ?? false
            }
            let effectsCreateContext = isolates || blend != .normal || opacity < 1 || appliesCSSFilter || hasClippingEffect
            let startsContext = element.path.isEmpty || embeddedRoot || svgHost || effectsCreateContext
            var decoration: [Layer] = []
            if style["background-image"] != nil || style["background-color"] != nil {
                let backgrounds = css.backgrounds(for: element)
                let metrics = filterStyle(for: element)
                let currentColor = metrics.color ?? CGColor(gray: 0, alpha: 1)
                let fill = EBookCSSColor.isCurrent(style["background-color"])
                    ? currentColor : EBookCSSColor.resolve(style["background-color"])
                if let fill, fill.alpha > 0 {
                    let bounds = backgroundBox.rect(for: backgrounds.colorClip)
                    let positionedLink = style["position"]?.lowercased() == "absolute" && element.link != nil
                    let colorLink = backgrounds.layers.isEmpty && (contents.isEmpty || positionedLink) ? link : nil
                    var layer = Layer(content: .fill(fill, bounds), clip: clip, link: colorLink)
                    layer.pointerRegion = .paths(fill: CGPath(rect: bounds, transform: nil), rule: .winding)
                    decoration = [layer]
                    if corners.isRounded { Layer.clip(&decoration, to: backgroundBox.path(for: backgrounds.colorClip)) }
                }
                let rightToLeft = clips.rightToLeft(element, style: style)
                let pagePositioningArea: CGRect? = backgrounds.layers.contains(where: \.fixedToPage)
                    && usesPageBackgroundPositioning(element) ? CGRect(origin: .zero, size: size) : nil
                for background in backgrounds.layers.reversed() {
                    let intrinsic: EBookImageIntrinsicSize?
                    if let reference = background.source.reference {
                        guard let image = resources.imageSize(reference), image.width > 0, image.height > 0 else { continue }
                        intrinsic = resources.svgIntrinsicSize(reference)
                            ?? .init(width: image.width, height: image.height, ratio: image.width / image.height)
                    } else { intrinsic = nil }
                    guard let tiles = background.placement.tiles(intrinsic: intrinsic, geometry: backgroundBox, transform: .identity,
                        visible: clip, em: metrics.em, viewport: size, rightToLeft: rightToLeft,
                        positioningArea: background.fixedToPage ? pagePositioningArea : nil) else { continue }
                    let paint = EBookCSSBackground.Paint(source: background.source, tiles: tiles,
                                                              em: metrics.em, currentColor: currentColor)
                    var layer = Layer(content: .background(paint), clip: clip, link: link)
                    layer.pointerRegion = .content
                    var layers = [layer]
                    if corners.isRounded { Layer.clip(&layers, to: backgroundBox.path(for: background.placement.clip)) }
                    Layer.composite(1, blendMode: background.blendMode, layers: &layers, in: layers.indices)
                    decoration += layers
                }
                if backgrounds.layers.contains(where: { $0.blendMode != .normal }) {
                    Layer.composite(1, isolate: true, layers: &decoration, in: decoration.indices)
                }
            }
            let canvas: [BoxPaint]
            if !startsContext, paintsBackgroundOnCanvas(element), !decoration.isEmpty {
                canvas = [BoxPaint(phase: .canvas, layers: decoration)]
                decoration.removeAll()
            } else {
                canvas = []
            }
            let overflowPath: CGPath?
            if corners.isRounded, ["img", "svg"].contains(element.name) {
                overflowPath = box.path(for: .content)
            } else if surface.clipsOverflow, corners.isRounded || paddingBox != surface.paddingFrame {
                overflowPath = box.path(for: .padding)
            } else {
                overflowPath = nil
            }
            if let overflowPath {
                for index in contents.indices {
                    Layer.clipOverflow(&contents[index].layers, to: overflowPath, ancestor: element.path)
                }
            }
            if let shadowValue = style["box-shadow"], shadowValue.lowercased() != "none" {
                let metrics = filterStyle(for: element)
                let shadows = EBookBoxShadow.resolve(shadowValue, border: rect, insets: surface.insets, corners: corners,
                                                         em: metrics.em, viewport: size, currentColor: metrics.color)
                let collapsedCell = surface.isCell && inheritedTableProperty("border-collapse", at: element, style: style) == "collapse"
                    && ["td", "th"].contains(element.name)
                var outside: [Layer] = []
                for shadow in shadows where shadow.inset || !collapsedCell {
                    let layer = Layer(content: .boxShadow(shadow), clip: clip, link: nil)
                    if shadow.inset { decoration.append(layer) }
                    else { outside.append(layer) }
                }
                decoration = outside + decoration
            }
            for (path, color) in EBookBoxBorder.paints(for: surface.borders, in: rect, corners: corners) where !path.isEmpty {
                let fill = Vector.Paint(path: path, source: .color(color))
                var layer = Layer(content: .vector(Vector(fill: fill, stroke: nil, fillRule: .winding, order: [.fill])),
                                  clip: clip, link: nil)
                layer.pointerRegion = .content
                decoration.append(layer)
            }
            func recordAnchor(in layers: inout [Layer]) {
                guard !fittedImage, !svgHost, element.range.isEmpty || element.name == "img",
                      resources.recordsAnchor(for: element) else { return }
                for index in layers.indices { layers[index].anchorPaths.append(element.path) }
            }
            if !startsContext {
                var paint = canvas
                if isPositioned {
                    // A positioned auto box groups its normal artwork, while positioned descendants still join the enclosing context.
                    let own = decoration + BoxPaint.inPaintOrder(contents.filter { !$0.phase.isPositioned })
                    if !own.isEmpty { paint.append(BoxPaint(phase: .positioned(0), layers: own)) }
                    paint += contents.filter { $0.phase.isPositioned }
                } else if isAllocated {
                    let own = decoration + BoxPaint.inPaintOrder(contents.filter { !$0.phase.isPositioned })
                    if !own.isEmpty { paint.append(BoxPaint(phase: .content, layers: own)) }
                    paint += contents.filter { $0.phase.isPositioned }
                } else {
                    if !decoration.isEmpty { paint.append(BoxPaint(phase: .background, layers: decoration)) }
                    paint += contents
                }
                for index in paint.indices { recordAnchor(in: &paint[index].layers) }
                return paint
            }
            var layers = contents.filter { $0.phase.isCanvas }.flatMap(\.layers) + decoration
                + BoxPaint.inPaintOrder(contents.filter { !$0.phase.isCanvas })
            if svgHost {
                Layer.composite(opacity, blendMode: blend, isolate: isolates, layers: &layers, in: layers.indices)
            } else {
                var maskStyle = style
                if style["mask-image"]?.localizedCaseInsensitiveContains("currentcolor") == true,
                   EBookCSSColor.resolve(style["color"]) == nil {
                    for depth in (0..<element.path.count).reversed() {
                        guard let ancestor = textLayout.chapter.element(at: Array(element.path.prefix(depth))),
                              let color = css.declarations(for: ancestor)["color"],
                              EBookCSSColor.resolve(color) != nil else { continue }
                        maskStyle["color"] = color
                        break
                    }
                }
                let mask = try svgMask(maskStyle, bounds: rect, geometry: box,
                                       viewport: size, transform: .identity, clip: drawingClip, em: em,
                                       resources: resources, chain: [])
                let filter: EBookSVGFilters.Plan?
                if appliesCSSFilter {
                    let localInk = layers.reduce(CGRect.null) { $0.union($1.filterInkBounds) }
                        .offsetBy(dx: -rect.minX, dy: -rect.minY)
                    let filterStyle = filterStyle(for: element)
                    filter = try filters.plan(for: style["filter"], bounds: CGRect(origin: .zero, size: rect.size),
                                          ink: localInk, viewport: rect.size,
                                          transform: CGAffineTransform(translationX: rect.minX, y: rect.minY),
                                          clip: clip, em: filterStyle.em, color: filterStyle.color) { image, frame, viewport, map in
                        try filterArtwork(image, in: frame, viewport: viewport, transform: map,
                                          owner: element, resources: resources, chain: [])
                    }
                } else { filter = nil }
                let pathClip: CGPath?
                if let source = style["clip-path"], source != "none" {
                    let border = CGRect(origin: .zero, size: rect.size)
                    let localBox = geometry(dx: -rect.minX, dy: -rect.minY)
                    let margin = surface.margin
                    let marginBox = CGRect(x: -margin.left, y: -margin.top, width: max(0, rect.width + margin.left + margin.right),
                                           height: max(0, rect.height + margin.top + margin.bottom))
                    pathClip = try clipPath(for: source, bounds: border, viewport: rect.size,
                                           transform: CGAffineTransform(translationX: rect.minX, y: rect.minY),
                                           geometry: localBox, margin: marginBox, em: filterStyle(for: element).em,
                                           rightToLeft: clips.rightToLeft(element, style: style), resources: resources)
                    if let pathClip {
                        for index in layers.indices { layers[index].intersectClip(pathClip) }
                    }
                } else { pathClip = nil }
                Layer.composite(opacity, clip: pathClip, mask: mask, filter: filter, blendMode: blend,
                                isolate: isolates || pathClip != nil, layers: &layers, in: layers.indices)
            }
            recordAnchor(in: &layers)
            if let transform, !layers.isEmpty {
                let ink = layers.reduce(CGRect.null) { $0.union($1.paintBounds) }
                let embedded = Embedded(transform: transform, bounds: ink, selectable: true, layers: layers)
                layers = [Layer(content: .embedded(embedded), clip: projectedClip, link: nil)]
            }
            if fixed {
                for index in layers.indices { layers[index].fixedContainingPath = fixedPath }
            }
            let phase: BoxPaint.Phase = isPositioned || effectsCreateContext ? .positioned(zIndex ?? 0) : .content
            return layers.isEmpty ? [] : [BoxPaint(phase: phase, layers: layers)]
        }

        /**
         * @brief 块级容器内部收集到的常规流子元素描述（区分行内原子盒与块级子盒）。
         */
        private struct InlineChild {
            /// @brief 对应的章节元素。
            let element: EBookChapter.Element
            /// @brief 该子元素继承或自带的超链接目标。
            let link: EBookChapter.Link?
            /// @brief 子元素的计算样式声明。
            let style: [String: String]
            /// @brief 是否作为行内原子替换盒（如 `inline-block`、`inline-flex`、`inline-grid`、`img`、`svg`）参与行内排版。
            let isAtomic: Bool
            /// @brief 是否由 CSS `display` 显式指定为行内级盒。
            let explicit: Bool
        }

        /**
         * @brief 已完成预测量并插入到行内投影字符串中的单个原子内联盒元数据。
         */
        private struct InlineBox {
            /// @brief 原始子元素描述。
            let child: InlineChild
            /// @brief 预测量得到的边框盒尺寸。
            let bounds: CGSize
            /// @brief 回填绘制阶段传入子盒的固定尺寸分配信息。
            let allocation: FlexAllocation
            /// @brief 子盒的四边外边距。
            let margins: EBookBoxInsets
            /// @brief 基线到外边距框行顶边的对齐距离。
            let baseline: CGFloat
            /// @brief CSS `vertical-align` 对齐关键字或偏移值。
            let alignment: String
            /// @brief 该原子对象占位符（`\u{fffc}`）在投影属性字符串中的 UTF-16 偏移。
            let offset: Int
            /// @brief 若子盒首字符原为折叠空格且需裁剪，则记录该源文本偏移。
            let trimmedLeadingSpace: Int?

            /**
             * @brief 返回该原子盒含外边距在内的交叉轴总跨度。
             *
             * @param mode 所在行的书写模式。
             * @return 横排时返回含上下外边距的总高度，竖排时返回含左右外边距的总宽度。
             */
            func crossExtent(in mode: EBookWritingMode) -> CGFloat {
                mode == .horizontal ? margins.top + bounds.height + margins.bottom : margins.left + bounds.width + margins.right
            }
        }

        /**
         * @brief 递归展平无独立盒的行内包装元素，收集直接参与块级容器排版的子盒与原子内联项列表。
         *
         * @param owner 父级块容器元素。
         * @param inheritedLink 从父容器继承的超链接目标。
         * @param resources 外部资源回调集合。
         * @return 按文档顺序排列的子元素列表。
         */
        private func flowChildren(of owner: EBookChapter.Element, inheritedLink: EBookChapter.Link?, resources: Resources) -> [InlineChild] {
            var result: [InlineChild] = []
            func append(_ element: EBookChapter.Element, link inherited: EBookChapter.Link?) {
                guard ownsBox(element) else { return }
                let style = css.svgDeclarations(for: element)
                if style["display"] == "none", element.range.isEmpty { return }
                let link = element.link ?? inherited
                let display = style["display"] ?? ""
                let inlineGrid = EBookGridLayout.Display(display) == .inline
                let explicit = inlineGrid || ["inline-block", "inline-flex", "-webkit-inline-flex", "inline-table", "inline"].contains(display)
                let replaced = element.name == "img" || element.name == "svg" || element.image != nil
                let atomic = !element.isFormula && (inlineGrid || ["inline-block", "inline-flex", "-webkit-inline-flex", "inline-table"].contains(display)
                    || (replaced && (display.isEmpty || display == "inline")))
                if atomic, style["display"] != "none", style["visibility"] != "hidden",
                   !["absolute", "fixed"].contains(style["position"] ?? ""), resources.legacyPageImage != element.path {
                    result.append(.init(element: element, link: link, style: style, isAtomic: true, explicit: explicit))
                } else if !ownsFixedBox(element, style: style),
                          style["display"] != "none", style["visibility"] != "hidden" {
                    for child in children[element.path, default: []] { append(child, link: link) }
                } else {
                    result.append(.init(element: element, link: link, style: style, isAtomic: false, explicit: false))
                }
            }
            for child in children[owner.path, default: []] { append(child, link: inheritedLink) }
            return result
        }

        /**
         * @brief 生成一个局部 `Resources` 副本，在 `layoutRange` 映射时跳过原子内联盒起始处被合并的折叠空格。
         *
         * @param resources 原始资源回调集。
         * @param offset 需要裁剪的前导空格源文本偏移；为 `nil` 时原样返回。
         * @return 调整后的 `Resources` 实例。
         */
        private func inlineResources(_ resources: Resources, trimming offset: Int?) -> Resources {
            guard let offset else { return resources }
            var local = resources
            local.layoutRange = { range in
                resources.layoutRange(range.lowerBound == offset && !range.isEmpty
                    ? (offset + 1)..<range.upperBound : range)
            }
            return local
        }

        /**
         * @brief 对混排有正文文本与行内原子盒（`inline-block`、`inline-grid`、图像等）的段落区间执行 Core Text 行内排版。
         *
         * 通过 `CTRunDelegate` 占位符为每个原子盒预留步进与基线空间，排版后再按占位符位置回填各原子盒的实际绘制图层。
         *
         * @param children 本段落区间内的原子内联子项列表。
         * @param sourceRange 本段落区间对应的源文本 UTF-16 范围。
         * @param owner 所属块级父元素。
         * @param available 可用布局矩形。
         * @param mode 当前书写模式。
         * @param widthDefinite 父容器宽度是否确定。
         * @param heightDefinite 父容器高度是否确定。
         * @param containing 绝对定位包含块矩形。
         * @param fixedBlock 固定定位包含块信息。
         * @param clip 当前裁切矩形。
         * @param link 继承的超链接目标。
         * @param resources 外部资源回调集。
         * @param opacity 继承的不透明度。
         * @param measureOnly 是否仅测量不生成绘制图层。
         * @return 排版完成的行内区域尺寸、图层与首末基线。
         * @throws 测量子盒或任务取消时抛出错误。
         */
        private func layoutInline(_ children: [InlineChild], sourceRange: Range<Int>, owner: EBookChapter.Element,
                                  in available: CGRect, mode: EBookWritingMode, widthDefinite: Bool, heightDefinite: Bool,
                                  containing: CGRect,
                                  fixedBlock: FixedBlock, clip: CGRect, link: EBookChapter.Link?,
                                  resources: Resources, opacity: CGFloat, measureOnly: Bool) throws -> BoxLayout {
            let projected = NSMutableAttributedString()
            var spans: [EBookLayout.InlineProjection.Span] = []
            var boxes: [InlineBox] = []
            var start = sourceRange.lowerBound
            var previousBox: [Int]?
            let chapterText = textLayout.chapter.text
            let ownerMetrics = filterStyle(for: owner)
            let ownerRange = resources.layoutRange(sourceRange)
            let ownerFont = ownerRange.lowerBound < text.length
                ? EBookFont.read(text, at: ownerRange.lowerBound) : nil
            #if !EBOOK_HB_ONLY
            let font = ownerFont ?? (hb != nil
                ? .hb(EBookHBFont(families: ["Times New Roman"], size: ownerMetrics.em))
                : .native(CTFontCreateWithName("Times New Roman" as CFString, ownerMetrics.em, nil)))
            #else
            let font = ownerFont ?? .hb(EBookHBFont(families: ["Times New Roman"], size: ownerMetrics.em))
            #endif
            let vertical = mode != .horizontal
            // In both vertical progressions line-over is physically right. Use the central
            // baseline of the vertical em box for alignment and synthesized object baselines.
            let ascent = vertical ? font.size / 2 : font.ascent
            let descent = vertical ? font.size / 2 : font.descent
            let xMiddle = vertical ? 0 : font.xHeight / 2
            func appendText(_ source: Range<Int>) {
                guard !source.isEmpty else { return }
                let range = resources.layoutRange(source)
                guard !range.isEmpty else { return }
                let local = projected.length
                projected.append(text.attributedSubstring(from: NSRange(range)))
                spans.append(.init(local: local..<projected.length, original: range))
            }

            func appendSpace(at offset: Int, retaining allowed: Range<Int>) {
                // Keep the original offset when its space already belonged to the gap. A space
                // recovered from a collapsed or discarded source run does not consume another offset.
                guard projected.length > 0, projected.mutableString.character(at: projected.length - 1) != 0x0a else { return }
                if allowed.contains(offset), chapterText.collapsedSpaces.contains(offset) {
                    appendText(offset..<offset + 1)
                } else {
                    let index = resources.layoutRange(offset..<min(chapterText.length, offset + 1)).lowerBound
                    var attributes = text.length > 0 ? text.attributes(at: min(index, text.length - 1), effectiveRange: nil) : [:]
                    attributes.removeValue(forKey: .init(TextAttribute.runDelegate as String))
                    projected.append(NSAttributedString(string: " ", attributes: attributes))
                }
            }

            func appendGap(to limit: Int, before next: [Int]?) {
                guard start <= limit else { return }
                func exteriorSpace(in offsets: ClosedRange<Int>) -> Int? {
                    chapterText.whitespace(at: offsets, afterBox: previousBox, beforeBox: next)
                }
                var lower = start
                var upper = limit
                if previousBox != nil, lower < upper, chapterText.paragraphSeparators.contains(lower) { lower += 1 }
                if next != nil, lower < upper, chapterText.paragraphSeparators.contains(upper - 1) { upper -= 1 }
                let leading = lower
                let trailing = upper
                if previousBox != nil, lower < upper, chapterText.collapsedSpaces.contains(lower) { lower += 1 }
                if next != nil, lower < upper, chapterText.collapsedSpaces.contains(upper - 1) { upper -= 1 }
                if lower == upper {
                    if next != nil, let offset = exteriorSpace(in: start...limit) {
                        appendSpace(at: offset, retaining: start..<limit)
                    }
                    return
                }
                if previousBox != nil, let offset = exteriorSpace(in: start...leading) {
                    appendSpace(at: offset, retaining: start..<lower)
                }
                appendText(lower..<upper)
                if next != nil, let offset = exteriorSpace(in: max(upper, trailing - 1)...limit) {
                    appendSpace(at: offset, retaining: upper..<limit)
                }
            }

            func authoredLength(_ value: String?, relative: CGFloat, em: CGFloat, definite: Bool = true) -> CGFloat? {
                guard let value, definite || !value.contains("%") else { return nil }
                return length(value, relative: relative, em: em)
                    ?? EBookCSSMeasurement(value, allowsViewportUnits: true)?.resolve(relative: relative, em: em, viewport: size)
            }

            func automaticInlineSize(of child: InlineChild, em: CGFloat, mode: EBookWritingMode,
                                     resources: Resources) -> CGFloat {
                let vertical = mode != .horizontal
                let availableInline = vertical ? available.height : available.width
                let style = child.style
                let range = resources.layoutRange(child.element.range)
                var preferred: CGFloat = 0
                if let hb, !range.isEmpty {
                    let size = try? hb.measure(range, extent: 32_768, mode: mode)
                    preferred = ceil((vertical ? size?.height : size?.width) ?? 0) + 1
                } else if !range.isEmpty, vertical {
                    #if !EBOOK_HB_ONLY
                    let bounds = CGRect(origin: .zero, size: CGSize(width: max(available.width, em * 2), height: 32_768))
                    let frame = EBookFixedPage.textFrame(range, in: bounds, mode: mode, height: bounds.height, using: setter)
                    preferred = (CTFrameGetLines(frame) as! [CTLine]).map { CGFloat(CTLineGetTypographicBounds($0, nil, nil, nil)) }.max() ?? 0
                    #endif
                } else if !range.isEmpty {
                    #if !EBOOK_HB_ONLY
                    let extent = CTFramesetterSuggestFrameSizeWithConstraints(setter,
                        CFRange(location: range.lowerBound, length: range.count), nil, CGSize(width: 32_768, height: 32_768), nil)
                    preferred = ceil(extent.width) + 1
                    #endif
                }
                if preferred == 0, child.element.name == "img", let alt = child.element.attributes["alt"],
                   let value = Self.normalizedLabel(alt) {
                    let label = resources.alternativeText(value, child.element.range.lowerBound)
                    if let hb {
                        let body = try? EBookHBText(label, embedded: [], mode: .horizontal, resources: hb.fonts)
                        preferred = vertical ? em : ceil((try? body?.measure(0..<label.length, extent: 32_768).width) ?? 0) + 1
                    } else {
                        #if !EBOOK_HB_ONLY
                        let line = CTLineCreateWithAttributedString(label)
                        preferred = vertical ? em : ceil(CTLineGetTypographicBounds(line, nil, nil, nil)) + 1
                        #endif
                    }
                }
                let itemSizes = self.children[child.element.path, default: []].compactMap { item -> CGFloat? in
                    let own = css.svgDeclarations(for: item)
                    guard own["display"] != "none", !["absolute", "fixed"].contains(own["position"] ?? "") else { return nil }
                    let name = vertical ? "height" : "width"
                    if let authored = authoredLength(own[name] ?? own["inline-size"] ?? item.attributes[name],
                                                     relative: availableInline, em: em) { return authored }
                    return item.image.flatMap(resources.imageSize).map { vertical ? $0.height : $0.width }
                }
                if ["inline-flex", "-webkit-inline-flex"].contains(style["display"] ?? ""),
                   !["column", "column-reverse"].contains(style["flex-direction"] ?? "") {
                    let gap = authoredLength(style["column-gap"], relative: availableInline, em: em) ?? 0
                    preferred = max(preferred, itemSizes.reduce(0, +) + CGFloat(max(0, itemSizes.count - 1)) * gap)
                } else { preferred = max(preferred, itemSizes.max() ?? 0) }
                let padding = edges("padding", style: style, width: available.width, em: em)
                let border = EBookBoxBorder.insets(for: EBookBoxBorder.resolve(style) { filterStyle(for: child.element) })
                let insets = vertical ? padding.top + padding.bottom + border.top + border.bottom
                    : padding.left + padding.right + border.left + border.right
                return min(availableInline, preferred + insets)
            }

            let paragraphBox = CGRect(origin: .zero, size: available.size)
            for child in children {
                try Task.checkCancellation()
                let element = child.element
                appendGap(to: element.range.lowerBound, before: element.path)
                start = max(start, element.range.upperBound)
                previousBox = element.path
                let trimmedLeadingSpace = !element.range.isEmpty && chapterText.collapsedSpaces.contains(element.range.lowerBound)
                    ? element.range.lowerBound : nil
                let boxResources = inlineResources(resources, trimming: trimmedLeadingSpace)
                let style = child.style
                let metrics = filterStyle(for: element)
                let edge = edges("margin", style: style, width: available.width, em: metrics.em)
                let margins = EBookBoxInsets(top: edge.top, right: edge.right, bottom: edge.bottom, left: edge.left)
                let childMode = EBookWritingMode.authored(EBookWritingMode.cssValue(in: style)) ?? mode
                let childVertical = childMode != .horizontal
                let inlineProperty = childVertical ? "height" : "width"
                let specifiedInline = style[inlineProperty] ?? style["inline-size"] ?? element.attributes[inlineProperty]
                let intrinsic = element.image.flatMap(resources.imageSize) ?? (element.name == "svg" ? viewBox(element)?.size : nil)
                let specified = authoredLength(specifiedInline, relative: childVertical ? available.height : available.width,
                                               em: metrics.em, definite: childVertical ? heightDefinite : widthDefinite)
                let isGrid = EBookGridLayout.Display(style["display"]) == .inline
                let gridSizing: InlineGridSizing?
                if isGrid, intrinsic == nil {
                    gridSizing = try measureInlineGrid(child, mode: childMode, available: available.size, margins: margins,
                        preferred: specified, definite: .init(width: widthDefinite, height: heightDefinite),
                        resources: boxResources, em: metrics.em)
                } else { gridSizing = nil }
                let fallback = gridSizing?.borderInline ?? (specified == nil && intrinsic == nil
                    ? automaticInlineSize(of: child, em: metrics.em, mode: childMode, resources: boxResources) : nil)
                let sizing = FlexAllocation(width: childVertical ? nil : fallback, height: childVertical ? fallback : nil,
                                            reference: available.size, widthDefinite: widthDefinite, heightDefinite: heightDefinite,
                                            gridRepeatAxes: gridSizing?.repeatAxes)
                let measured = try box(element, flow: paragraphBox, containing: containing, clip: clip, link: child.link,
                                       resources: boxResources, parentOpacity: opacity, measureOnly: true, parentMode: mode,
                                       fixedBlock: fixedBlock, allocation: sizing, reportsInlineBaseline: true)
                let bounds = measured.boxSize
                let allocation = FlexAllocation(width: bounds.width, height: bounds.height, reference: available.size,
                                                 widthDefinite: widthDefinite, heightDefinite: heightDefinite,
                                                 gridRepeatAxes: gridSizing?.repeatAxes)
                let alignment = css.nonInheritedValue(style["vertical-align"], for: "vertical-align", at: element) ?? "baseline"
                let across = vertical ? margins.left + bounds.width + margins.right : margins.top + bounds.height + margins.bottom
                let crossExtent = max(0, across)
                let baselineSource = isGrid
                    ? (style["baseline-source"] == "last" ? measured.baselines.last : measured.baselines.first)
                    : measured.baselines.last
                let defaultBaseline = if let value = baselineSource, intrinsic == nil, vertical == childVertical,
                    isGrid || [nil, "visible"].contains(style["overflow"]) { value + (vertical ? margins.right : margins.top) }
                    else { vertical ? crossExtent / 2 : crossExtent }
                let baseline: CGFloat
                switch alignment {
                case "top", "text-top": baseline = ascent
                case "bottom", "text-bottom": baseline = crossExtent - descent
                case "middle": baseline = crossExtent / 2 + xMiddle
                case "sub": baseline = defaultBaseline - font.size * 0.2
                case "super": baseline = defaultBaseline + font.size * 0.33
                default:
                    let localStyle = text.length > 0 ? text.attributes(at: min(text.length - 1, resources.layoutRange(element.range).lowerBound),
                                                                       effectiveRange: nil) : [:]
                    #if !EBOOK_HB_ONLY
                    let paragraph = localStyle[NSAttributedString.Key(TextAttribute.paragraphStyle as String)]
                    #endif
                    var lineHeight: CGFloat = 0
                    #if !EBOOK_HB_ONLY
                    if let paragraph, CFGetTypeID(paragraph as CFTypeRef) == CTParagraphStyleGetTypeID() {
                        CTParagraphStyleGetValueForSpecifier(paragraph as! CTParagraphStyle, .minimumLineHeight,
                                                             MemoryLayout<CGFloat>.size, &lineHeight)
                    }
                    #endif
                    if lineHeight <= 0 { lineHeight = ascent + descent }
                    baseline = defaultBaseline + (authoredLength(alignment, relative: lineHeight, em: metrics.em) ?? 0)
                }
                let offset = projected.length
                let along = vertical ? margins.top + bounds.height + margins.bottom : margins.left + bounds.width + margins.right
                let metricsBox = AttachmentMetrics(ascent: max(0, baseline), descent: max(0, crossExtent - baseline),
                                                       advance: max(0, along))
                var attrs = ownerRange.lowerBound < text.length ? text.attributes(at: ownerRange.lowerBound, effectiveRange: nil) : [:]
                font.apply(to: &attrs)
                // Use sideways glyph metrics for the invisible object marker. This makes its run
                // position the reserved advance origin even in a native vertical Core Text frame.
                attrs[.init(TextAttribute.verticalForms as String)] = false
                attrs[.init(TextAttribute.foregroundColor as String)] = CGColor(gray: 0, alpha: 0)
                attrs[.ebookAttachmentMetrics] = metricsBox
                #if !EBOOK_HB_ONLY
                if hb == nil {
                    guard let marker = metricsBox.makeDelegate() else { continue }
                    attrs[.init(TextAttribute.runDelegate as String)] = marker
                }
                #endif
                attrs.removeValue(forKey: EBookTypography.verticalDescenderLift)
                projected.append(NSAttributedString(string: "\u{fffc}", attributes: attrs))
                boxes.append(.init(child: child, bounds: bounds, allocation: allocation, margins: margins,
                                   baseline: baseline, alignment: alignment, offset: offset, trimmedLeadingSpace: trimmedLeadingSpace))
            }
            appendGap(to: sourceRange.upperBound, before: nil)
            guard projected.length > 0 else { return .init(flowSize: .zero, paint: [], boxSize: .zero) }
            let frameRect: CGRect
            let rawLines: [EBookLayout.Line]
            if let hb {
                let body = try EBookHBText(projected, embedded: [], mode: mode, resources: hb.fonts)
                rawLines = try EBookLayout.hbLines(body, range: 0..<projected.length, rect: available, mode: mode)
                let used = (rawLines.last?.bounds.maxY ?? available.minY) - available.minY
                frameRect = vertical ? available : CGRect(origin: available.origin, size: CGSize(
                    width: available.width, height: min(available.height, ceil(used) + 1)))
            } else {
                #if !EBOOK_HB_ONLY
                let projectedSetter = CTFramesetterCreateWithAttributedString(projected)
                if vertical {
                    frameRect = available
                } else {
                    let estimated = CTFramesetterSuggestFrameSizeWithConstraints(projectedSetter, CFRange(), nil, available.size, nil)
                    frameRect = CGRect(origin: available.origin, size: CGSize(width: available.width,
                        height: min(available.height, max(0, ceil(estimated.height) + 1))))
                }
                guard !frameRect.isEmpty else { return .init(flowSize: .zero, paint: [], boxSize: .zero) }
                let frame = EBookFixedPage.textFrame(0..<projected.length, in: frameRect, mode: mode,
                                                       height: size.height, using: projectedSetter)
                rawLines = EBookLayout.framedColumn(frame, in: frameRect, mode: mode).lines
                #else
                throw PublicationReadError.resourceLimit
                #endif
            }
            guard !rawLines.isEmpty else { return .init(flowSize: .zero, paint: [], boxSize: .zero) }
            let textRect: CGRect
            let extent: CGSize
            if vertical {
                let occupied = mode == .verticalRightToLeft
                    ? available.maxX - (rawLines.map(\.bounds.minX).min() ?? available.maxX)
                    : (rawLines.map(\.bounds.maxX).max() ?? available.minX) - available.minX
                let width = min(available.width, max(1, ceil(occupied) + 1))
                let x = mode == .verticalRightToLeft ? available.maxX - width : available.minX
                textRect = CGRect(x: x, y: available.minY, width: width, height: available.height)
                let height = (rawLines.map(\.bounds.maxY).max() ?? available.minY) - available.minY
                extent = CGSize(width: width, height: min(available.height, ceil(height)))
            } else {
                textRect = frameRect
                extent = frameRect.size
            }
            func baseline(of line: EBookLayout.Line) -> CGFloat {
                vertical ? available.maxX - line.baseline.x : line.baseline.y - textRect.minY
            }
            let baselines = BoxBaselines(first: rawLines.first.map(baseline), last: rawLines.last.map(baseline))
            guard !measureOnly else { return .init(flowSize: extent, paint: [], boxSize: extent, baselines: baselines) }
            let lines = EBookLayout.inlineLines(rawLines, projection: .init(spans: spans))
            var paint: [BoxPaint] = [.init(phase: .content, layers: [.init(content: .inlineText(lines, textRect), clip: clip, link: link)])]
            let byOffset = Dictionary(uniqueKeysWithValues: boxes.map { ($0.offset, $0) })
            for placement in EBookLayout.inlineObjects(rawLines, offsets: Set(byOffset.keys)) {
                guard let item = byOffset[placement.offset] else { continue }
                let crossExtent = item.crossExtent(in: mode)
                let origin: CGPoint
                if vertical {
                    let x = switch item.alignment {
                    case "top": placement.lineBox.maxX - crossExtent
                    case "bottom": placement.lineBox.minX
                    default: placement.baseline.x + item.baseline - crossExtent
                    }
                    origin = CGPoint(x: x + item.margins.left, y: placement.baseline.y + item.margins.top)
                } else {
                    let y = switch item.alignment {
                    case "top": placement.lineBox.minY
                    case "bottom": placement.lineBox.maxY - crossExtent
                    default: placement.baseline.y - item.baseline
                    }
                    origin = CGPoint(x: placement.baseline.x + item.margins.left, y: y + item.margins.top)
                }
                let layout = try box(item.child.element, flow: CGRect(origin: origin, size: item.bounds), containing: containing,
                                     clip: clip, link: item.child.link, resources: inlineResources(resources, trimming: item.trimmedLeadingSpace),
                                     parentOpacity: opacity, parentMode: mode, fixedBlock: fixedBlock, allocation: item.allocation)
                paint += layout.paint
            }
            return .init(flowSize: extent, paint: paint, boxSize: extent, baselines: baselines)
        }

        /**
         * @brief Flex 或 Grid 容器中的单个常规流子项（真实元素或匿名文本段）及其 `order` 排序权重。
         */
        private struct FlowItem {
            /// @brief 对应的子元素；匿名文本段时为 `nil`。
            let element: EBookChapter.Element?
            /// @brief 子项在章节源文本中的 UTF-16 范围。
            let range: Range<Int>
            /// @brief 解析后的样式声明字典（匿名项为空字典）。
            let style: [String: String]
            /// @brief CSS `order` 排序值，默认为 `0`。
            let order: Int
        }

        /**
         * @brief 收集 Flex/Grid 容器内的常规流子项（含自动包装的匿名文本段并按 `order` 稳定排序）与脱离文档流的绝对/固定定位子元素。
         *
         * @param owner Flex 或 Grid 容器元素。
         * @param properties 需要解析 `inherit` 关键字的非继承布局属性名集合。
         * @return 排序后的常规流子项数组与定位子元素数组。
         */
        private func flowItems(of owner: EBookChapter.Element, properties: Set<String>)
            -> (items: [FlowItem], positioned: [EBookChapter.Element]) {
            var parts: [FlowItem] = []
            var positioned: [EBookChapter.Element] = []
            var next = owner.range.lowerBound
            func anonymous(until end: Int) {
                guard next < end else { return }
                let whitespace: Set<unichar> = [0x09, 0x0a, 0x0c, 0x0d, 0x20]
                var start = next
                var limit = end
                while start < limit, whitespace.contains(source.character(at: start)) { start += 1 }
                while start < limit, whitespace.contains(source.character(at: limit - 1)) { limit -= 1 }
                if start < limit { parts.append(.init(element: nil, range: start..<limit, style: [:], order: 0)) }
            }
            for child in children[owner.path, default: []] {
                anonymous(until: child.range.lowerBound)
                next = max(next, child.range.upperBound)
                var childStyle = css.svgDeclarations(for: child)
                guard childStyle["display"] != "none" else { continue }
                if ["absolute", "fixed"].contains(childStyle["position"] ?? "") {
                    positioned.append(child)
                } else {
                    for key in properties where childStyle[key]?.lowercased() == "inherit" {
                        childStyle[key] = css.nonInheritedValue(childStyle[key], for: key, at: child)
                    }
                    parts.append(.init(element: child, range: child.range, style: childStyle, order: childStyle["order"].flatMap(Int.init) ?? 0))
                }
            }
            anonymous(until: owner.range.upperBound)
            parts = parts.enumerated().sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }.map(\.element)

            return (parts, positioned)
        }

        /**
         * @brief 执行 CSS Flexbox 容器的测量、弹性伸缩分配、对齐排布与子项绘制。
         *
         * @param owner Flex 容器元素。
         * @param style 容器的计算样式。
         * @param frame 容器内容框矩形。
         * @param widthDefinite 容器宽度是否确定。
         * @param heightDefinite 容器高度是否确定。
         * @param containing 绝对定位包含块矩形。
         * @param fixedBlock 固定定位包含块描述。
         * @param clip 当前裁切矩形。
         * @param link 继承的超链接目标。
         * @param resources 外部资源回调集。
         * @param mode 容器的书写模式。
         * @param em 当前字体字号。
         * @param opacity 继承的不透明度。
         * @param measureOnly 是否仅测量尺寸而不生成图层。
         * @return Flex 容器的内容尺寸与子项图层结果。
         * @throws 布局测量出错或任务取消时抛出错误。
         */
        private func flexBox(_ owner: EBookChapter.Element, style: [String: String], frame: CGRect,
                             widthDefinite: Bool, heightDefinite: Bool, containing: CGRect, fixedBlock: FixedBlock,
                             clip: CGRect, link: EBookChapter.Link?, resources: Resources,
                             mode: EBookWritingMode, em: CGFloat, opacity: CGFloat, measureOnly: Bool) throws -> BoxLayout {
            typealias Flex = EBookFlexLayout
            let axes = Flex.Axes(mode: mode, rightToLeft: clips.rightToLeft(owner, style: style), style: style)
            let contentSize = axes.transpose(frame.size)
            let main = (axes.mainIsHorizontal ? widthDefinite : heightDefinite) ? contentSize.width : nil
            let cross = (axes.mainIsHorizontal ? heightDefinite : widthDefinite) ? contentSize.height : nil
            let inline = axes.row ? main : cross
            let block = axes.row ? cross : main
            func lengthValue(_ value: String?, relative: CGFloat?, font: CGFloat = 16) -> CGFloat? {
                guard let value, relative != nil || !value.contains("%") else { return nil }
                let resolved = length(value, relative: relative ?? 0, em: font)
                    ?? EBookCSSMeasurement(value, allowsViewportUnits: true)?.resolve(relative: relative ?? 0, em: font, viewport: size)
                return resolved.map { min(32_768, max(-32_768, $0)) }
            }
            let columnGap = max(0, lengthValue(style["column-gap"], relative: inline, font: em) ?? 0)
            let rowGap = max(0, lengthValue(style["row-gap"], relative: block, font: em) ?? 0)
            let defaultAlignment = css.nonInheritedValue(style["align-items"], for: "align-items", at: owner) ?? "stretch"
            let engine = Flex(axes: axes, mainGap: axes.row ? columnGap : rowGap, crossGap: axes.row ? rowGap : columnGap,
                              mainAlignment: css.nonInheritedValue(style["justify-content"], for: "justify-content", at: owner) ?? "normal",
                              lineAlignment: css.nonInheritedValue(style["align-content"], for: "align-content", at: owner) ?? "normal")
            let (parts, positioned) = flowItems(of: owner, properties: EBookFlexLayout.properties)

            func dimensions(_ range: Range<Int>, limit: CGSize) -> CGSize {
                let actual = resources.layoutRange(range)
                guard !actual.isEmpty, limit.width > 0, limit.height > 0 else { return .zero }
                if let hb {
                    let measured = try? hb.measure(actual, extent: mode == .horizontal ? limit.width : limit.height, mode: mode)
                    return CGSize(width: min(limit.width, ceil(measured?.width ?? 0) + 1),
                                  height: min(limit.height, ceil(measured?.height ?? 0) + 1))
                }
                #if !EBOOK_HB_ONLY
                if mode != .horizontal {
                    let textFrame = EBookFixedPage.textFrame(actual, in: CGRect(origin: .zero, size: limit),
                                                                  mode: mode, height: size.height, using: setter)
                    let lines = CTFrameGetLines(textFrame) as! [CTLine]
                    guard !lines.isEmpty else { return .zero }
                    var origins = [CGPoint](repeating: .zero, count: lines.count)
                    CTFrameGetLineOrigins(textFrame, CFRange(), &origins)
                    let bounds = zip(lines, origins).reduce(CGRect.null) { extent, line in
                        extent.union(EBookLayout.makeLine(line.0, baseline: CGPoint(x: line.1.x, y: limit.height - line.1.y),
                                                               mode: mode).bounds)
                    }
                    return CGSize(width: min(limit.width, ceil(bounds.width) + 1), height: min(limit.height, ceil(bounds.height) + 1))
                }
                let extent = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: actual.lowerBound, length: actual.count), nil, limit, nil)
                return CGSize(width: min(limit.width, ceil(extent.width) + 1), height: min(limit.height, ceil(extent.height) + 1))
                #else
                return .zero
                #endif
            }

            func allocation(width: CGFloat?, height: CGFloat?) -> FlexAllocation {
                .init(width: width, height: height, reference: frame.size, widthDefinite: widthDefinite, heightDefinite: heightDefinite)
            }

            func measuredBox(_ part: FlowItem, width: CGFloat?, height: CGFloat?) throws -> CGSize {
                if let element = part.element {
                    return try box(element, flow: frame, containing: containing, clip: clip, link: link,
                                   resources: resources, parentOpacity: opacity, measureOnly: true, parentMode: mode,
                                   fixedBlock: fixedBlock, allocation: allocation(width: width, height: height)).boxSize
                }
                return dimensions(part.range, limit: CGSize(width: width ?? 32_768, height: height ?? 32_768))
            }

            var items: [Flex.Item] = []
            var preferredCross: [CGFloat?] = []
            for part in parts {
                try Task.checkCancellation()
                let itemStyle = part.style
                let metrics: (em: CGFloat, color: CGColor?) = part.element.map { filterStyle(for: $0) } ?? (em, nil)
                let font = metrics.em
                let itemMode = EBookWritingMode.authored(EBookWritingMode.cssValue(in: itemStyle)) ?? mode
                let itemAxes = EBookTableAxes(mode: itemMode, rightToLeft: part.element.map {
                    clips.rightToLeft($0, style: itemStyle)
                } ?? axes.logical.rightToLeft)
                let padding = edges("padding", style: itemStyle, width: frame.width, em: font)
                let borders = EBookBoxBorder.insets(for: EBookBoxBorder.resolve(itemStyle) { metrics })
                let insets = axes.transpose(CGSize(width: padding.left + padding.right + borders.left + borders.right,
                                                   height: padding.top + padding.bottom + borders.top + borders.bottom))
                let marginNames = EBookCSS.words(in: (itemStyle["margin"] ?? "0")[...]).map(String.init)
                let margins = EBookBoxCorners.expand((1...4).contains(marginNames.count) ? marginNames : ["0"])
                var physical: [EBookBoxBorder.Side: Flex.Margin] = [:]
                for (side, fallback) in zip(EBookBoxBorder.Side.allCases, margins) {
                    let logicalName = switch itemAxes.logical(side) {
                    case .inlineStart: "margin-inline-start"
                    case .inlineEnd: "margin-inline-end"
                    case .blockStart: "margin-block-start"
                    case .blockEnd: "margin-block-end"
                    }
                    let value = itemStyle[logicalName] ?? itemStyle["margin-\(side.rawValue)"] ?? fallback
                    physical[side] = .init(value: lengthValue(value, relative: inline, font: font) ?? 0, automatic: value == "auto")
                }
                let margin = axes.edges(physical)
                let sameAxis = axes.mainIsHorizontal != itemAxes.vertical
                let mainName = axes.mainIsHorizontal ? "width" : "height"
                let crossName = axes.mainIsHorizontal ? "height" : "width"
                let mainLogical = sameAxis ? "inline-size" : "block-size"
                let crossLogical = sameAxis ? "block-size" : "inline-size"
                func authored(_ key: String, _ logical: String) -> String? {
                    itemStyle[key] ?? itemStyle[logical] ?? part.element?.attributes[key]
                }
                let borderBox = itemStyle["box-sizing"] == "border-box"
                func borderSize(_ value: String?, reference: CGFloat?, decoration: CGFloat) -> CGFloat? {
                    lengthValue(value, relative: reference, font: font).flatMap {
                        $0 >= 0 ? max(decoration, $0 + (borderBox ? 0 : decoration)) : nil
                    }
                }
                let authoredMain = borderSize(authored(mainName, mainLogical), reference: main, decoration: insets.width)
                let authoredCross = borderSize(authored(crossName, crossLogical), reference: cross, decoration: insets.height)
                let intrinsic = part.element.flatMap { element in
                    element.image.flatMap(resources.imageSize) ?? (element.name == "svg" ? viewBox(element)?.size : nil)
                }.map(axes.transpose)
                let content = dimensions(part.range, limit: CGSize(width: 32_768, height: 32_768))
                let textSize = axes.transpose(content)
                func inlineMinimum() -> CGFloat {
                    if !sameAxis { return textSize.width }
                    if (itemStyle["white-space"] ?? style["white-space"]) == "nowrap" { return textSize.width }
                    let range = resources.layoutRange(part.range)
                    guard !range.isEmpty else { return 0 }
                    let value = text.string as NSString
                    let original = value.substring(with: NSRange(range))
                    var start = range.lowerBound
                    var longest: CGFloat = 0
                    for word in original.components(separatedBy: .whitespacesAndNewlines) {
                        let end = start + word.utf16.count
                        if start < end, end <= range.upperBound {
                            if let hb {
                                let width = try? hb.measure(start..<end, extent: 32_768).width
                                longest = max(longest, width ?? 0)
                                start = end + 1
                                continue
                            }
                            #if !EBOOK_HB_ONLY
                            let wordRange = CFRange(location: start, length: end - start)
                            let line = CTTypesetterCreateLine(CTFramesetterGetTypesetter(setter), wordRange)
                            longest = max(longest, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
                            #endif
                        }
                        start = end + 1
                    }
                    return min(textSize.width, ceil(longest))
                }
                let basisValue = itemStyle["flex-basis"] ?? "auto"
                let basisOverride = borderSize(basisValue, reference: main, decoration: insets.width)
                let naturalMain: CGFloat
                if let intrinsic, intrinsic.width > 0, intrinsic.height > 0 {
                    naturalMain = authoredCross.map { max(0, $0 - insets.height) * intrinsic.width / intrinsic.height } ?? intrinsic.width
                } else if basisValue == "min-content" {
                    naturalMain = inlineMinimum()
                } else if sameAxis || basisOverride != nil || authoredMain != nil {
                    naturalMain = textSize.width
                } else {
                    let physicalCross = authoredCross ?? cross.map { max(0, $0 - margin.cross[0].value - margin.cross[1].value) }
                    let natural = try measuredBox(part, width: axes.mainIsHorizontal ? nil : physicalCross,
                                                  height: axes.mainIsHorizontal ? physicalCross : nil)
                    naturalMain = max(0, axes.transpose(natural).width - insets.width)
                }
                let basis = basisOverride ?? (basisValue == "auto" ? authoredMain : nil) ?? naturalMain + insets.width
                let overflow = itemStyle["overflow"] ?? "visible"
                let minContent = ["visible", "clip"].contains(overflow) ? (intrinsic == nil ? inlineMinimum() : naturalMain) : 0
                let autoMinimum = min(authoredMain ?? 32_768, minContent + insets.width)
                let maximum = borderSize(authored("max-\(mainName)", "max-\(mainLogical)"), reference: main,
                                         decoration: insets.width) ?? 32_768
                let minimum = borderSize(authored("min-\(mainName)", "min-\(mainLogical)"), reference: main,
                                         decoration: insets.width) ?? min(maximum, autoMinimum)
                let crossMaximum = borderSize(authored("max-\(crossName)", "max-\(crossLogical)"), reference: cross,
                                              decoration: insets.height) ?? 32_768
                let crossMinimum = borderSize(authored("min-\(crossName)", "min-\(crossLogical)"), reference: cross,
                                              decoration: insets.height) ?? insets.height
                let alignSelf = itemStyle["align-self"]
                let alignment = alignSelf == nil || alignSelf == "auto" ? defaultAlignment : alignSelf!
                var item = Flex.Item(basis: basis, mainPadding: insets.width, mainLimits: .init(minimum: minimum, maximum: maximum),
                                     crossLimits: .init(minimum: crossMinimum, maximum: crossMaximum), margins: margin,
                                     crossSize: authoredCross, alignment: alignment, style: itemStyle)
                if alignment.hasSuffix("baseline"), mode == .horizontal, !axes.wrapReverse, axes.mainIsHorizontal {
                    let start = resources.layoutRange(part.range).lowerBound
                    if start < text.length, !part.range.isEmpty,
                       let value = EBookFont.read(text, at: start) {
                        item.baseline = padding.top + borders.top + value.ascent
                    } else if let authoredCross { item.baseline = authoredCross }
                }
                items.append(item)
                let inlineLimit = cross.map { max(0, $0 - margin.cross[0].value - margin.cross[1].value) }
                let inlinePreferred = textSize.height + insets.height
                preferredCross.append(!sameAxis && intrinsic == nil && inlinePreferred > 0
                    ? min(inlineLimit ?? inlinePreferred, inlinePreferred) : nil)
            }

            let result = try engine.arrange(items, main: main, cross: cross) { index, flexibleMain in
                if let preferred = preferredCross[index] { return preferred }
                let natural = try measuredBox(parts[index], width: axes.mainIsHorizontal ? flexibleMain : nil,
                                              height: axes.mainIsHorizontal ? nil : flexibleMain)
                return axes.transpose(natural).height
            }
            let extent = axes.transpose(result.size)
            guard !measureOnly else { return .init(flowSize: extent, paint: [], boxSize: extent) }
            var paint: [BoxPaint] = []
            for (part, item) in zip(parts, result.frames) {
                let rect = axes.physical(item, within: result.size, at: frame.origin)
                if let element = part.element {
                    let layout = try box(element, flow: rect, containing: containing, clip: clip, link: link, resources: resources,
                                         parentOpacity: opacity, parentMode: mode, fixedBlock: fixedBlock,
                                         allocation: allocation(width: rect.width, height: rect.height))
                    paint += layout.paint
                } else {
                    let range = resources.layoutRange(part.range)
                    if !range.isEmpty, !rect.isEmpty {
                        let layer = Layer(content: try textContent(range, rect, mode), clip: clip, link: link)
                        paint.append(.init(phase: .content, layers: [layer]))
                    }
                }
            }
            let staticFrame = CGRect(origin: frame.origin, size: extent)
            for child in positioned {
                let layout = try box(child, flow: staticFrame, containing: containing, clip: clip, link: link, resources: resources,
                                     parentOpacity: opacity, parentMode: mode, fixedBlock: fixedBlock)
                paint += layout.paint
            }
            return .init(flowSize: extent, paint: paint, boxSize: extent)
        }

        /**
         * @brief 内联 Grid 容器（`display: inline-grid`）的内联尺寸预测量结果。
         */
        private struct InlineGridSizing {
            /// @brief 经 `min`/`max` 约束后的边框盒内联总尺寸。
            let borderInline: CGFloat
            /// @brief 允许展开自动重复轨道的物理轴标记。
            let repeatAxes: GridRepeatAxes
        }

        /**
         * @brief 为 `inline-grid` 容器按 `min-content`/`max-content`/fit-content 规则预测量边框盒内联尺寸。
         *
         * @param child 内联 Grid 子元素描述。
         * @param mode 该 Grid 自身的书写模式。
         * @param available 父容器可用物理尺寸。
         * @param margins Grid 外边距。
         * @param preferred 显式声明的内联内容/边框尺寸（若存在）。
         * @param definite 父容器各轴尺寸的确定性标记。
         * @param resources 外部资源回调集。
         * @param em 当前字体字号。
         * @return 测量得到的内联尺寸与重复轨道轴配置；无法规划 Grid 时返回 `nil`。
         * @throws 任务取消或网格规划异常时抛出错误。
         */
        private func measureInlineGrid(_ child: InlineChild, mode: EBookWritingMode, available: CGSize,
                                       margins: EBookBoxInsets, preferred: CGFloat?, definite: GridRepeatAxes,
                                       resources: Resources, em: CGFloat) throws -> InlineGridSizing? {
            let style = child.style
            let axes = EBookTableAxes(mode: mode, rightToLeft: clips.rightToLeft(child.element, style: style))
            let reference = axes.transpose(available)
            let marginSize = axes.dimensions(margins)
            let padding = edges("padding", style: style, width: available.width, em: em)
            let borders = EBookBoxBorder.insets(for: EBookBoxBorder.resolve(style) { filterStyle(for: child.element) })
            let decoration = axes.transpose(CGSize(width: padding.left + padding.right + borders.left + borders.right,
                                                   height: padding.top + padding.bottom + borders.top + borders.bottom))
            let borderBox = style["box-sizing"] == "border-box"
            let inlineProperty = axes.vertical ? "height" : "width"
            let blockProperty = axes.vertical ? "width" : "height"
            let inlineDefinite = axes.vertical ? definite.height : definite.width
            let blockDefinite = axes.vertical ? definite.width : definite.height
            func declaredSize(_ value: String?, reference: CGFloat, definite: Bool) -> CGFloat? {
                guard let value, definite || !value.contains("%"),
                      let result = EBookCSSMeasurement(value, nonnegative: true, allowsViewportUnits: true)?
                        .resolve(relative: reference, em: em, viewport: size), result.isFinite else { return nil }
                return min(32_768, result)
            }
            func borderSize(_ content: CGFloat, decoration: CGFloat) -> CGFloat {
                max(decoration, content + (borderBox ? 0 : decoration))
            }
            let cross = declaredSize(style[blockProperty] ?? style["block-size"] ?? child.element.attributes[blockProperty],
                                     reference: reference.height, definite: blockDefinite)
            let repeatAxes = GridRepeatAxes(width: axes.vertical ? cross != nil : preferred != nil,
                                            height: axes.vertical ? preferred != nil : cross != nil)
            let borderInline: CGFloat
            if let preferred {
                borderInline = borderSize(preferred, decoration: decoration.width)
            } else {
                let innerBlock = cross.map { borderSize($0, decoration: decoration.height) - decoration.height }
                guard let plan = try gridPlan(child.element, style: style, axes: axes, inline: nil, block: innerBlock,
                                              repeatAxes: repeatAxes, resources: resources, em: em) else { return nil }
                let columns = plan.placed.columns
                let lower = plan.columns.layout(columns, contributions: plan.columnSizes, minimumContent: true).extent
                let upper = plan.columns.layout(columns, contributions: plan.columnSizes).extent
                let room = max(0, reference.width - marginSize.width - decoration.width)
                let contentSize: CGFloat
                switch style[inlineProperty] ?? style["inline-size"] {
                case "min-content": contentSize = lower
                case "max-content": contentSize = upper
                default: contentSize = max(lower, min(upper, room))
                }
                borderInline = decoration.width + contentSize
            }
            let minimum = declaredSize(style["min-" + inlineProperty] ?? style["min-inline-size"],
                                       reference: reference.width, definite: inlineDefinite)
                .map { borderSize($0, decoration: decoration.width) } ?? decoration.width
            let maximum = declaredSize(style["max-" + inlineProperty] ?? style["max-inline-size"],
                                       reference: reference.width, definite: inlineDefinite)
                .map { borderSize($0, decoration: decoration.width) } ?? .infinity
            return InlineGridSizing(borderInline: max(minimum, min(maximum, borderInline)), repeatAxes: repeatAxes)
        }

        /**
         * @brief 单个 Grid 轴（列轴或行轴）的显式/隐式轨道定义、间距与对齐参数。
         */
        private struct GridAxisSizing {
            /// @brief 该轴上确定的可用空间尺寸；不确定时为 `nil`。
            let available: CGFloat?
            /// @brief 显式模板轨道列表（含 `auto-fit` 信息）。
            let explicit: EBookGridLayout.TrackList
            /// @brief 隐式自动轨道模板序列。
            let automatic: [EBookGridLayout.Track]
            /// @brief 显式轨道总数（取轨道模板与命名区域的最大值）。
            let count: Int
            /// @brief 网格线名称到索引列表的映射。
            let names: [String: [Int]]
            /// @brief 轨道间距（`column-gap` 或 `row-gap`）。
            let gap: CGFloat
            /// @brief 轨道整体对齐方式（`justify-content` 或 `align-content`）。
            let alignment: String?

            /**
             * @brief 根据子项尺寸贡献计算指定轨道区间内各轨道的坐标与总跨度。
             *
             * @param range 实际占用的轨道索引范围（可包含负隐式轨道）。
             * @param contributions 各网格子项对该轴的最小与首选尺寸贡献。
             * @param minimumContent 是否按最小内容尺寸求解，默认为 `false`。
             * @return 求解后的网格轴坐标布局结果。
             */
            func layout(_ range: Range<Int>, contributions: [EBookGridLayout.Contribution], minimumContent: Bool = false)
                -> EBookGridLayout.Axis {
                EBookGridLayout.size(range, explicit: explicit.tracks, explicitCount: count, automatic: automatic,
                                          gap: gap, available: available, alignment: alignment, contributions: contributions,
                                          autoFit: explicit.autoFit, minimumContent: minimumContent)
            }
        }

        /**
         * @brief Grid 容器完成轨道解析、子项网格放置与列向尺寸贡献收集后的中间规划结果。
         */
        private struct GridPlan {
            /// @brief 排序后的常规流网格子项列表。
            let parts: [FlowItem]
            /// @brief 容器内的绝对/固定定位子元素列表。
            let positioned: [EBookChapter.Element]
            /// @brief 自动与显式放置算法生成的网格区域分配结果。
            let placed: EBookGridLayout.Placement
            /// @brief 各网格子项的测量参数对象列表。
            let measurements: [GridItem]
            /// @brief 列轴轨道配置。
            let columns: GridAxisSizing
            /// @brief 行轴轨道配置。
            let rows: GridAxisSizing
            /// @brief 各子项对列轨道的尺寸贡献列表。
            let columnSizes: [EBookGridLayout.Contribution]

            /**
             * @brief 根据子项样式与显式网格线命名表解析其行列放置请求。
             *
             * @param style 子项的 CSS 声明字典。
             * @param columns 列轴轨道配置。
             * @param rows 行轴轨道配置。
             * @return 供网格放置算法使用的放置请求对象。
             */
            static func placement(_ style: [String: String], columns: GridAxisSizing, rows: GridAxisSizing)
                -> EBookGridLayout.Item {
                .init(columns: .init(.init(style["grid-column-start"]), .init(style["grid-column-end"]),
                                     explicit: columns.count, names: columns.names),
                      rows: .init(.init(style["grid-row-start"]), .init(style["grid-row-end"]),
                                  explicit: rows.count, names: rows.names))
            }
        }

        /**
         * @brief 解析 Grid 模板、执行子项放置并收集所有网格子项的列向尺寸贡献。
         *
         * @param owner Grid 容器元素。
         * @param style 容器计算样式。
         * @param axes 容器的逻辑轴转换器。
         * @param inline 确定的内联轴可用尺寸；不确定时为 `nil`。
         * @param block 确定的块轴可用尺寸；不确定时为 `nil`。
         * @param repeatAxes 可选的重复轨道允许轴配置。
         * @param resources 外部资源回调集。
         * @param em 当前字体字号。
         * @return 构造好的 `GridPlan`；放置超出限制失败时返回 `nil`。
         * @throws 任务取消时抛出错误。
         */
        private func gridPlan(_ owner: EBookChapter.Element, style: [String: String], axes: EBookTableAxes,
                              inline: CGFloat?, block: CGFloat?, repeatAxes: GridRepeatAxes?,
                              resources: Resources, em: CGFloat) throws -> GridPlan? {
            typealias Grid = EBookGridLayout
            let repeatsInline = axes.vertical ? repeatAxes?.height != false : repeatAxes?.width != false
            let repeatsBlock = axes.vertical ? repeatAxes?.width != false : repeatAxes?.height != false
            func lengthValue(_ value: String?, reference: CGFloat?, font: CGFloat) -> CGFloat? {
                guard let value, reference != nil || !value.contains("%"),
                      let length = EBookCSSMeasurement(value, allowsViewportUnits: true)?
                        .resolve(relative: reference ?? 0, em: font, viewport: size),
                      length.isFinite else { return nil }
                return max(-32_768, min(32_768, length))
            }
            let template = Grid.Template(style["grid-template-areas"])
            let columnGap = max(0, lengthValue(style["column-gap"], reference: inline, font: em) ?? 0)
            let rowGap = max(0, lengthValue(style["row-gap"], reference: block, font: em) ?? 0)
            let columnTracks = Grid.TrackList(style["grid-template-columns"], available: repeatsInline ? inline : nil, gap: columnGap) {
                lengthValue($0, reference: inline, font: em)
            }
            let rowTracks = Grid.TrackList(style["grid-template-rows"], available: repeatsBlock ? block : nil, gap: rowGap) {
                lengthValue($0, reference: block, font: em)
            }
            let autoColumns = Grid.TrackList(style["grid-auto-columns"], permitsRepeat: false) { lengthValue($0, reference: inline, font: em) }
            let autoRows = Grid.TrackList(style["grid-auto-rows"], permitsRepeat: false) { lengthValue($0, reference: block, font: em) }
            let columnCount = max(template.columns, columnTracks.tracks.count)
            let rowCount = max(template.rows, rowTracks.tracks.count)
            let columnNames = template.addingLines(to: columnTracks.lines, inColumns: true)
            let rowNames = template.addingLines(to: rowTracks.lines, inColumns: false)
            let (parts, positioned) = flowItems(of: owner, properties: Grid.properties)
            let column = GridAxisSizing(available: inline, explicit: columnTracks, automatic: autoColumns.tracks,
                                        count: columnCount, names: columnNames, gap: columnGap, alignment: style["justify-content"])
            let row = GridAxisSizing(available: block, explicit: rowTracks, automatic: autoRows.tracks,
                                     count: rowCount, names: rowNames, gap: rowGap, alignment: style["align-content"])
            let requested = parts.map { GridPlan.placement($0.style, columns: column, rows: row) }
            guard let placed = try Grid.place(requested, columns: columnCount, rows: rowCount, flow: style["grid-auto-flow"]) else { return nil }
            let measurements = try parts.map { part in
                try Task.checkCancellation()
                return gridItem(part, axes: axes, inline: inline, resources: resources, font: em)
            }
            let columnSizes = zip(measurements, placed.areas).map { item, area -> Grid.Contribution in
                let fixed = item.borderSize(alongInline: true, reference: inline, viewport: size)
                let content = item.constrain(fixed ?? item.preferredInline, alongInline: true, reference: inline, viewport: size)
                let overflow = item.style["overflow"] ?? "visible"
                let minimum = item.constrain(fixed ?? (["visible", "clip"].contains(overflow) ? item.minimumInline : 0),
                                             alongInline: true, reference: inline, viewport: size)
                let margin = item.inlineMargins.reduce(0) { $0 + $1.value }
                return .init(span: area.columns, minimum: max(0, minimum + margin), preferred: max(0, content + margin))
            }
            return GridPlan(parts: parts, positioned: positioned, placed: placed, measurements: measurements,
                            columns: column, rows: row, columnSizes: columnSizes)
        }

        /**
         * @brief 执行 CSS Grid 容器的轨道尺寸求解、子项对齐布局、网格定位绝对元素处理及基线上报。
         *
         * @param owner Grid 容器元素。
         * @param style 容器计算样式。
         * @param frame 容器内容框矩形。
         * @param widthDefinite 宽度是否确定。
         * @param heightDefinite 高度是否确定。
         * @param containing 绝对定位包含块矩形。
         * @param ownsContaining 当前 Grid 容器自身是否建立了绝对定位包含块（支持按网格线定位绝对子元素）。
         * @param fixedBlock 固定定位包含块信息。
         * @param clip 当前裁切矩形。
         * @param link 继承的超链接目标。
         * @param resources 外部资源回调集。
         * @param mode 容器书写模式。
         * @param em 当前字体字号。
         * @param opacity 继承的不透明度。
         * @param measureOnly 是否仅测量尺寸与基线。
         * @param reportsInlineBaseline 是否向父行内上下文上报首末基线。
         * @param repeatAxes 可选的重复轨道允许轴配置。
         * @return Grid 排版结果；若网格规划失败则返回 `nil`。
         * @throws 子盒排版或任务取消时抛出错误。
         */
        private func gridBox(_ owner: EBookChapter.Element, style: [String: String], frame: CGRect,
                             widthDefinite: Bool, heightDefinite: Bool, containing: CGRect, ownsContaining: Bool, fixedBlock: FixedBlock,
                             clip: CGRect, link: EBookChapter.Link?, resources: Resources,
                             mode: EBookWritingMode, em: CGFloat, opacity: CGFloat, measureOnly: Bool,
                             reportsInlineBaseline: Bool, repeatAxes: GridRepeatAxes?) throws -> BoxLayout? {
            typealias Grid = EBookGridLayout
            let axes = EBookTableAxes(mode: mode, rightToLeft: clips.rightToLeft(owner, style: style))
            let reference = axes.transpose(frame.size)
            let inline = (axes.vertical ? heightDefinite : widthDefinite) ? reference.width : nil
            let block = (axes.vertical ? widthDefinite : heightDefinite) ? reference.height : nil
            guard let plan = try gridPlan(owner, style: style, axes: axes, inline: inline, block: block,
                                          repeatAxes: repeatAxes, resources: resources, em: em) else { return nil }
            let parts = plan.parts
            let placed = plan.placed
            let measurements = plan.measurements
            let columns = plan.columns.layout(placed.columns, contributions: plan.columnSizes)
            var items: [(item: GridItem, x: CGFloat, width: CGFloat, height: CGFloat)] = []
            var rowSizes: [Grid.Contribution] = []
            for ((part, area), measurement) in zip(zip(parts, placed.areas), measurements) {
                try Task.checkCancellation()
                let column = columns.bounds(area.columns)
                let item = inline == nil ? gridItem(part, axes: axes, inline: columns.extent, resources: resources, font: em)
                    : measurement
                let justifySelf = item.style["justify-self"]
                let justify = justifySelf == nil || justifySelf == "auto" ? style["justify-items"] ?? "normal" : justifySelf!
                let authored = item.borderSize(alongInline: true, reference: column.size, viewport: size)
                let proposed = authored ?? (item.stretches(justify, isReplaced: item.intrinsic != nil, margins: item.inlineMargins)
                    ? max(0, column.size - item.inlineMargins.reduce(0) { $0 + $1.value })
                    : max(item.minimumInline, min(item.preferredInline, column.size - item.inlineMargins.reduce(0) { $0 + $1.value })))
                let width = item.constrain(proposed, alongInline: true, reference: column.size, viewport: size)
                let x = column.origin + item.offset(in: column.size, using: width, margins: item.inlineMargins, alignment: justify)
                let naturalBlock: CGFloat
                if let authoredBlock = item.borderSize(alongInline: false, reference: block, viewport: size) {
                    naturalBlock = authoredBlock
                } else if let image = item.intrinsic, image.width > 0 {
                    naturalBlock = max(0, width - item.insets.width) * image.height / image.width + item.insets.height
                } else if let element = part.element {
                    let available = axes.transpose(CGSize(width: column.size, height: reference.height))
                    let allocated = axes.transpose(CGSize(width: width, height: 0))
                    let measured = try box(element, flow: CGRect(origin: frame.origin, size: available), containing: containing,
                                           clip: clip, link: link, resources: resources, parentOpacity: opacity,
                                           measureOnly: true, parentMode: mode, fixedBlock: fixedBlock,
                                           allocation: .init(width: axes.vertical ? nil : allocated.width,
                                                             height: axes.vertical ? allocated.height : nil,
                                                             reference: available, widthDefinite: !axes.vertical,
                                                             heightDefinite: axes.vertical)).boxSize
                    naturalBlock = axes.transpose(measured).height
                } else {
                    naturalBlock = gridTextSize(part.range, limit: axes.transpose(CGSize(width: width, height: 32_768)),
                                                mode: mode, resources: resources).height
                }
                let height = item.constrain(naturalBlock, alongInline: false, reference: block, viewport: size)
                let extent = max(0, height + item.blockMargins.reduce(0) { $0 + $1.value })
                rowSizes.append(.init(span: area.rows, minimum: extent, preferred: extent))
                items.append((item, x, width, height))
            }
            let rows = plan.rows.layout(placed.rows, contributions: rowSizes)
            let logicalSize = CGSize(width: columns.extent, height: rows.extent)
            let extent = axes.transpose(logicalSize)
            let first = reportsInlineBaseline ? placed.areas.indices.min { lhs, rhs in
                let a = placed.areas[lhs], b = placed.areas[rhs]
                return (a.rows.lowerBound, a.columns.lowerBound, lhs) < (b.rows.lowerBound, b.columns.lowerBound, rhs)
            } : nil
            let last = reportsInlineBaseline ? placed.areas.indices.max { lhs, rhs in
                let a = placed.areas[lhs], b = placed.areas[rhs]
                return (a.rows.upperBound, a.columns.upperBound, lhs) < (b.rows.upperBound, b.columns.upperBound, rhs)
            } : nil
            var baselines = BoxBaselines()
            if measureOnly, first == nil { return .init(flowSize: extent, paint: [], boxSize: extent) }
            var paint: [BoxPaint] = []
            for (index, entry) in zip(zip(parts, placed.areas), items).enumerated() {
                let ((part, area), sizes) = entry
                let contributes = index == first || index == last
                guard !measureOnly || contributes else { continue }
                try Task.checkCancellation()
                let column = columns.bounds(area.columns)
                let row = rows.bounds(area.rows)
                let item = sizes.item
                let alignSelf = item.style["align-self"]
                let alignment = alignSelf == nil || alignSelf == "auto" ? style["align-items"] ?? "normal" : alignSelf!
                let authored = item.borderSize(alongInline: false, reference: row.size, viewport: size)
                let proposed = authored ?? (item.stretches(alignment, isReplaced: item.intrinsic != nil, margins: item.blockMargins)
                    ? max(0, row.size - item.blockMargins.reduce(0) { $0 + $1.value }) : sizes.height)
                let height = item.constrain(proposed, alongInline: false, reference: row.size, viewport: size)
                let y = row.origin + item.offset(in: row.size, using: height, margins: item.blockMargins, alignment: alignment)
                let rect = axes.physical(CGRect(x: sizes.x, y: y, width: sizes.width, height: height),
                                         in: logicalSize, at: frame.origin)
                var itemBaselines = BoxBaselines()
                if let element = part.element {
                    let allocation = FlexAllocation(width: rect.width, height: rect.height,
                        reference: axes.transpose(CGSize(width: column.size, height: row.size)),
                        widthDefinite: true, heightDefinite: true)
                    let reports = contributes && item.ownInlineIsHorizontal == (mode == .horizontal)
                    let result = try box(element, flow: rect, containing: containing, clip: clip, link: link, resources: resources,
                                         parentOpacity: opacity, measureOnly: measureOnly, parentMode: mode, fixedBlock: fixedBlock,
                                         allocation: allocation, reportsInlineBaseline: reports)
                    itemBaselines = result.baselines
                    paint += result.paint
                } else {
                    let range = resources.layoutRange(part.range)
                    if !range.isEmpty, !rect.isEmpty {
                        if !measureOnly {
                            paint.append(.init(phase: .content, layers: [.init(content: try textContent(range, rect, mode), clip: clip, link: link)]))
                        }
                        if contributes { itemBaselines = gridTextBaselines(range, in: rect, mode: mode) }
                    }
                }
                if contributes {
                    let over = axes.vertical ? frame.minX + extent.width - rect.maxX : rect.minY - frame.minY
                    let synthesized = axes.vertical ? rect.width / 2 : rect.height
                    if index == first { baselines.first = over + (itemBaselines.first ?? synthesized) }
                    if index == last { baselines.last = over + (itemBaselines.last ?? synthesized) }
                }
            }
            if measureOnly { return .init(flowSize: extent, paint: [], boxSize: extent, baselines: baselines) }
            let staticFrame = CGRect(origin: frame.origin, size: extent)
            let padding = axes.logical(containing, in: logicalSize, at: frame.origin)
            for element in plan.positioned {
                let declarations = css.svgDeclarations(for: element)
                var childContaining = containing
                if ownsContaining, declarations["position"]?.lowercased() == "absolute" {
                    let column = columns.positionedBounds(.init(declarations["grid-column-start"]), .init(declarations["grid-column-end"]),
                        explicit: plan.columns.count, names: plan.columns.names, paddingEdges: padding.minX...padding.maxX)
                    let row = rows.positionedBounds(.init(declarations["grid-row-start"]), .init(declarations["grid-row-end"]),
                        explicit: plan.rows.count, names: plan.rows.names, paddingEdges: padding.minY...padding.maxY)
                    childContaining = axes.physical(CGRect(x: column.origin, y: row.origin, width: column.size, height: row.size),
                                                    in: logicalSize, at: frame.origin)
                }
                let result = try box(element, flow: staticFrame, containing: childContaining, clip: clip, link: link,
                                     resources: resources, parentOpacity: opacity, parentMode: mode, fixedBlock: fixedBlock)
                paint += result.paint
            }
            return .init(flowSize: extent, paint: paint, boxSize: extent, baselines: baselines)
        }

        /**
         * @brief 计算匿名网格文本项的首行与末行基线距离。
         *
         * @param range 布局文本 UTF-16 范围。
         * @param rect 文本项被分配的物理矩形。
         * @param mode 容器书写模式。
         * @return 首末基线距离记录。
         */
        private func gridTextBaselines(_ range: Range<Int>, in rect: CGRect, mode: EBookWritingMode) -> BoxBaselines {
            let lines: [EBookLayout.Line]
            if let hb {
                lines = (try? EBookLayout.hbLines(hb, range: range, rect: rect, mode: mode)) ?? []
            } else {
                #if !EBOOK_HB_ONLY
                let frame = EBookFixedPage.textFrame(range, in: rect, mode: mode, height: size.height, using: setter)
                lines = EBookLayout.framedColumn(frame, in: rect, mode: mode).lines
                #else
                lines = []
                #endif
            }
            func distance(_ line: EBookLayout.Line) -> CGFloat {
                mode == .horizontal ? line.baseline.y - rect.minY : rect.maxX - line.baseline.x
            }
            return .init(first: lines.first.map(distance), last: lines.last.map(distance))
        }

        /**
         * @brief 单个网格子项在轨道求解与单元格内对齐阶段所需的度量模型。
         */
        private struct GridItem {
            /// @brief 子项的样式声明字典。
            var style: [String: String]
            /// @brief 子项当前字体字号（`em`）。
            var font: CGFloat
            /// @brief 子项在容器内联轴起止两端的外边距。
            var inlineMargins: [EBookFlexLayout.Margin]
            /// @brief 子项在容器块轴起止两端的外边距。
            var blockMargins: [EBookFlexLayout.Margin]
            /// @brief 子项内边距与边框之和在容器逻辑轴上的总厚度。
            var insets: CGSize
            /// @brief 容器内联轴是否为水平方向。
            var inlineIsHorizontal: Bool
            /// @brief 子项自身书写模式的内联轴是否为水平方向。
            var ownInlineIsHorizontal: Bool
            /// @brief 替换元素在容器逻辑轴下的固有尺寸；非替换元素为 `nil`。
            var intrinsic: CGSize?
            /// @brief 含边框与内边距的最小内容内联尺寸。
            var minimumInline: CGFloat
            /// @brief 含边框与内边距的首选内容内联尺寸。
            var preferredInline: CGFloat

            /**
             * @brief 解析子项在指定逻辑轴上的 `width`/`height`（或带 `min-`/`max-` 前缀）边框盒尺寸。
             *
             * @param alongInline 为 `true` 时解析内联轴尺寸，为 `false` 时解析块轴尺寸。
             * @param prefix 属性名前缀（如 `""`、`"min-"`、`"max-"`）。
             * @param reference 百分比参考尺寸；不确定时为 `nil`。
             * @param viewport 页面视口尺寸。
             * @return 转换为边框盒口径后的尺寸；未声明或无法解析时返回 `nil`。
             */
            func borderSize(alongInline: Bool, prefix: String = "", reference: CGFloat?, viewport: CGSize) -> CGFloat? {
                let horizontal = alongInline == inlineIsHorizontal
                let physical = horizontal ? "width" : "height"
                let logical = horizontal == ownInlineIsHorizontal ? "inline-size" : "block-size"
                guard let value = style[prefix + physical] ?? style[prefix + logical],
                      reference != nil || !value.contains("%"),
                      let length = EBookCSSMeasurement(value, nonnegative: true, allowsViewportUnits: true)?
                        .resolve(relative: reference ?? 0, em: font, viewport: viewport),
                      length.isFinite else { return nil }
                let decoration = alongInline ? insets.width : insets.height
                return max(decoration, min(32_768, length) + (style["box-sizing"] == "border-box" ? 0 : decoration))
            }

            /**
             * @brief 将候选尺寸钳制在子项的最小/最大尺寸约束以及边框内边距总厚度之内。
             *
             * @param value 待约束的候选尺寸。
             * @param alongInline 是否沿内联轴约束。
             * @param reference 百分比参考尺寸。
             * @param viewport 页面视口尺寸。
             * @return 约束后的最终尺寸。
             */
            func constrain(_ value: CGFloat, alongInline: Bool, reference: CGFloat?, viewport: CGSize) -> CGFloat {
                let minimum = borderSize(alongInline: alongInline, prefix: "min-", reference: reference, viewport: viewport)
                    ?? (alongInline ? insets.width : insets.height)
                let maximum = borderSize(alongInline: alongInline, prefix: "max-", reference: reference, viewport: viewport) ?? 32_768
                return max(minimum, min(maximum, value))
            }

            /**
             * @brief 判断子项在给定的对齐方式、替换类型及外边距条件下是否应拉伸填满网格区域。
             *
             * @param alignment 生效的对齐属性值（`justify-self` 或 `align-self`）。
             * @param isReplaced 子项是否为替换元素。
             * @param margins 该轴起止两端的外边距列表。
             * @return 应拉伸填充时返回 `true`。
             */
            func stretches(_ alignment: String, isReplaced: Bool, margins: [EBookFlexLayout.Margin]) -> Bool {
                !margins.contains(where: \.automatic) && (alignment == "stretch" || (["auto", "normal"].contains(alignment) && !isReplaced))
            }

            /**
             * @brief 计算子项在网格区域单轴内的起始定位偏移，优先处理 `auto` 外边距，再按对齐关键字定位。
             *
             * @param area 网格区域在该轴上的总尺寸。
             * @param size 子项的边框盒尺寸。
             * @param margins 该轴起止两端的外边距。
             * @param alignment 对齐关键字（支持 `safe` 前缀）。
             * @return 子项相对于网格区域起点的偏移量。
             */
            func offset(in area: CGFloat, using size: CGFloat, margins: [EBookFlexLayout.Margin], alignment: String) -> CGFloat {
                let free = area - size - margins[0].value - margins[1].value
                if margins[0].automatic, free > 0 { return free / (margins[1].automatic ? 2 : 1) }
                if margins[1].automatic || margins[0].automatic { return margins[0].value }
                let safe = alignment.hasPrefix("safe ")
                let keyword = alignment.split(separator: " ").last ?? "start"
                let distance = safe ? max(0, free) : free
                switch keyword {
                case "center": return margins[0].value + distance / 2
                case "end", "flex-end", "self-end": return margins[0].value + distance
                default: return margins[0].value
                }
            }
        }

        /**
         * @brief 为单个网格流子项计算外边距、装饰厚度、固有尺寸以及最小/首选内联内容宽度。
         *
         * @param part 网格常规流子项。
         * @param axes 容器的逻辑轴转换器。
         * @param inline 容器内联轴参考宽度（供百分比计算）。
         * @param resources 外部资源回调集。
         * @param defaultFont 默认字体字号（用于匿名文本项）。
         * @return 构造好的 `GridItem` 度量模型。
         */
        private func gridItem(_ part: FlowItem, axes: EBookTableAxes, inline: CGFloat?,
                              resources: Resources, font defaultFont: CGFloat) -> GridItem {
            var style = part.style
            let mode = axes.mode
            let itemMode = EBookWritingMode.authored(EBookWritingMode.cssValue(in: style)) ?? mode
            let widthKey = itemMode == .horizontal ? "inline-size" : "block-size"
            let heightKey = itemMode == .horizontal ? "block-size" : "inline-size"
            for (physical, logical) in [("width", widthKey), ("height", heightKey)] where style[physical] == nil && style[logical] == nil {
                style[physical] = part.element?.attributes[physical]
            }
            let metrics = part.element.map { filterStyle(for: $0) } ?? (em: defaultFont, color: nil)
            let font = metrics.em
            let horizontal = mode == .horizontal
            let rightToLeft = part.element.map { clips.rightToLeft($0, style: style) } ?? axes.rightToLeft
            let ownAxes = EBookTableAxes(mode: itemMode, rightToLeft: rightToLeft)
            let pads = edges("padding", style: style, width: inline ?? 0, em: font)
            let padding = EBookBoxInsets(top: pads.top, right: pads.right, bottom: pads.bottom, left: pads.left)
            let borders = EBookBoxBorder.insets(for: EBookBoxBorder.resolve(style) { metrics })
            let padSize = axes.dimensions(padding)
            let borderSize = axes.dimensions(borders)
            let insets = CGSize(width: padSize.width + borderSize.width, height: padSize.height + borderSize.height)
            let marginWords = EBookCSS.words(in: (style["margin"] ?? "0")[...]).map(String.init)
            let margins = EBookBoxCorners.expand((1...4).contains(marginWords.count) ? marginWords : ["0"])
            var edges: [EBookTableAxes.Edge: EBookFlexLayout.Margin] = [:]
            for (side, fallback) in zip(EBookBoxBorder.Side.allCases, margins) {
                let key = switch ownAxes.logical(side) {
                case .inlineStart: "margin-inline-start"
                case .inlineEnd: "margin-inline-end"
                case .blockStart: "margin-block-start"
                case .blockEnd: "margin-block-end"
                }
                let value = style[key] ?? style["margin-\(side.rawValue)"] ?? fallback
                let length = EBookCSSMeasurement(value, allowsViewportUnits: true)?.resolve(relative: inline ?? 0,
                                                                                                  em: font, viewport: size)
                edges[axes.logical(side)] = .init(value: length.map { max(-32_768, min(32_768, $0)) } ?? 0, automatic: value == "auto")
            }
            let intrinsic = part.element.flatMap { element in
                element.image.flatMap(resources.imageSize) ?? (element.name == "svg" ? viewBox(element)?.size : nil)
            }.map(axes.transpose)
            let natural = intrinsic?.width ?? gridTextSize(part.range, limit: CGSize(width: 32_768, height: 32_768),
                                                           mode: mode, resources: resources).width
            var minimum = natural
            let range = resources.layoutRange(part.range)
            if intrinsic == nil, !range.isEmpty, style["white-space"] != "nowrap", itemMode == mode {
                #if !EBOOK_HB_ONLY
                let typesetter = hb == nil ? CTFramesetterGetTypesetter(setter) : nil
                #endif
                let original = (text.string as NSString).substring(with: NSRange(range))
                var start = range.lowerBound
                var end = start
                minimum = 0
                func measure(until limit: Int) {
                    guard start < limit else { return }
                    if let hb {
                        let width = try? hb.measure(start..<limit, extent: 32_768).width
                        minimum = max(minimum, ceil(width ?? 0))
                        return
                    }
                    #if !EBOOK_HB_ONLY
                    guard let typesetter else { return }
                    let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: limit - start))
                    minimum = max(minimum, ceil(CTLineGetTypographicBounds(line, nil, nil, nil)))
                    #endif
                }
                for character in original {
                    let length = character.utf16.count
                    if character.isWhitespace || character == "\u{200B}" {
                        measure(until: end)
                        start = end + length
                    } else if character.unicodeScalars.contains(where: {
                        (0x2e80...0x9fff).contains($0.value) || (0x20000...0x323af).contains($0.value)
                    }) {
                        measure(until: end)
                        start = end
                        measure(until: end + length)
                        start = end + length
                    } else if character == "-" || character == "\u{2010}" {
                        measure(until: end + length)
                        start = end + length
                    }
                    end += length
                    if end - range.lowerBound > 32_768 { break }
                }
                measure(until: end)
                minimum = min(minimum, natural)
            }
            return GridItem(style: style, font: font,
                            inlineMargins: [edges[.inlineStart, default: .init()], edges[.inlineEnd, default: .init()]],
                            blockMargins: [edges[.blockStart, default: .init()], edges[.blockEnd, default: .init()]],
                            insets: insets, inlineIsHorizontal: horizontal, ownInlineIsHorizontal: itemMode == .horizontal,
                            intrinsic: intrinsic, minimumInline: minimum + insets.width, preferredInline: natural + insets.width)
        }

        /**
         * @brief 在给定物理尺寸限制下测量网格匿名文本段的内联与块向占用尺寸。
         *
         * @param range 章节源文本 UTF-16 范围。
         * @param limit 可用物理约束尺寸。
         * @param mode 书写模式。
         * @param resources 外部资源回调集。
         * @return 逻辑坐标下的文本尺寸（`width` 为内联跨度，`height` 为块向跨度）。
         */
        private func gridTextSize(_ range: Range<Int>, limit: CGSize, mode: EBookWritingMode, resources: Resources) -> CGSize {
            let actual = resources.layoutRange(range)
            guard !actual.isEmpty, limit.width > 0, limit.height > 0 else { return .zero }
            if let hb {
                let vertical = mode != .horizontal
                guard let size = try? hb.measure(actual, extent: vertical ? limit.height : limit.width, mode: mode) else { return .zero }
                let width = min(limit.width, ceil(size.width) + 1), height = min(limit.height, ceil(size.height) + 1)
                return vertical ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
            }
            #if !EBOOK_HB_ONLY
            if mode == .horizontal {
                let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: actual.lowerBound, length: actual.count),
                                                                           nil, limit, nil)
                return CGSize(width: min(limit.width, ceil(measured.width) + 1), height: min(limit.height, ceil(measured.height) + 1))
            }
            let frame = CGRect(origin: .zero, size: limit)
            let textFrame = EBookFixedPage.textFrame(actual, in: frame, mode: mode, height: limit.height, using: setter)
            let lines = EBookLayout.framedColumn(textFrame, in: frame, mode: mode).lines
            guard !lines.isEmpty else { return .zero }
            let bounds = lines.reduce(CGRect.null) { $0.union($1.bounds) }
            return CGSize(width: min(limit.height, ceil(bounds.height) + 1), height: min(limit.width, ceil(bounds.width) + 1))
            #else
            return .zero
            #endif
        }

        /**
         * @brief 判断 `<body>` 元素的背景是否应按 CSS 规范传播绘制到根画布最底层。
         *
         * 仅当 `<html>` 根元素既无不透明背景色也无背景图层时返回 `true`。
         *
         * @param element 待检查元素。
         * @return 需传播至画布背景阶段时返回 `true`。
         */
        private func paintsBackgroundOnCanvas(_ element: EBookChapter.Element) -> Bool {
            guard element.name == "body", element.path.count == 1,
                  let root = textLayout.chapter.elements.first, root.name == "html" else { return false }
            let value = css.declarations(for: root)["background-color"]
            let color = EBookCSSColor.isCurrent(value) ? filterStyle(for: root).color ?? CGColor(gray: 0, alpha: 1)
                : EBookCSSColor.resolve(value)
            return (color?.alpha ?? 0) == 0 && css.backgrounds(for: root).layers.isEmpty
        }

        /**
         * @brief 沿 DOM 祖先链解析表格可继承属性（如 `border-collapse`、`border-spacing`、`caption-side`）的有效值。
         *
         * @param property 目标 CSS 属性名。
         * @param element 起始查询元素。
         * @param style 起始元素的样式声明字典。
         * @return 最近一层显式声明的非关键字属性值；未找到时返回 `nil`。
         */
        private func inheritedTableProperty(_ property: String, at element: EBookChapter.Element,
                                            style: [String: String]) -> String? {
            if let value = style[property], !["inherit", "unset", "revert", "revert-layer"].contains(value) { return value }
            var path = element.path
            while !path.isEmpty {
                path.removeLast()
                if let parent = textLayout.chapter.element(at: path), let value = css.declarations(for: parent)[property],
                   !["inherit", "unset", "revert", "revert-layer"].contains(value) { return value }
            }
            return nil
        }

        /**
         * @brief 递归计算表格单元格子树中替换媒体（图像、SVG）在内联方向上的最小需要跨度。
         *
         * @param element 待检查的元素。
         * @param vertical 表格是否处于竖排书写模式。
         * @param resources 外部资源回调集。
         * @return 子树中所有可见非定位媒体的最大内联尺寸。
         */
        private func tableMediaExtent(in element: EBookChapter.Element, vertical: Bool, resources: Resources) -> CGFloat {
            let style = css.declarations(for: element)
            guard style["display"] != "none", style["visibility"] != "hidden",
                  !["absolute", "fixed"].contains(style["position"]?.lowercased() ?? "") else { return 0 }
            if element.image != nil || element.name == "img" || element.name == "svg" {
                let side = vertical ? "height" : "width"
                let crossSide = vertical ? "width" : "height"
                let em = filterStyle(for: element).em
                if let declared = length(style[side] ?? element.attributes[side], em: em) { return max(0, declared) }
                if let image = element.image.flatMap(resources.imageSize) ?? viewBox(element)?.size {
                    let extent = vertical ? image.height : image.width
                    let cross = vertical ? image.width : image.height
                    let authored = length(style[crossSide] ?? element.attributes[crossSide], em: em)
                    return authored.flatMap { $0 > 0 && cross > 0 ? $0 * extent / cross : nil } ?? extent
                }
            }
            return children[element.path, default: []].reduce(0) { extent, child in
                max(extent, tableMediaExtent(in: child, vertical: vertical, resources: resources))
            }
        }

        /**
         * @brief 对表格的标题、行高分配、单元格内容及分离/折叠边框执行排版与绘制。
         *
         * @param table 解析好的表格结构。
         * @param borders 表格边框与逻辑轴配置。
         * @param columns 已求解的各列起始与终止边界数组。
         * @param frame 表格内容区域矩形。
         * @param insets 表格自身边框与内边距内缩量。
         * @param minimumBlock 表格主体需要满足的最小块向跨度。
         * @param containing 绝对定位包含块矩形。
         * @param fixedBlock 固定定位包含块信息。
         * @param clip 当前裁切矩形。
         * @param link 继承的超链接目标。
         * @param resources 外部资源回调集。
         * @param opacity 继承的不透明度。
         * @param measureOnly 是否仅测量表格尺寸。
         * @return 表格内容总尺寸、网格体外框矩形与绘制批次列表。
         * @throws 单元格排版出错或任务取消时抛出错误。
         */
        private func tableBox(_ table: EBookTable, borders: EBookTableBorders, columns: [CGFloat],
                              frame: CGRect, insets: EBookTableBorders.Insets, minimumBlock: CGFloat,
                              containing: CGRect, fixedBlock: FixedBlock, clip: CGRect, link: EBookChapter.Link?, resources: Resources,
                              opacity: CGFloat, measureOnly: Bool) throws -> (size: CGSize, grid: CGRect, paint: [BoxPaint]) {
            let axes = borders.axes
            let inlineSize = axes.transpose(frame.size).width
            let inlineBefore = axes.inlineStart(insets)
            let blockBefore = axes.blockStart(insets)
            let totalInsets = axes.dimensions(insets)
            let blockAfter = totalInsets.height - blockBefore

            func cellBox(_ element: EBookChapter.Element, in rect: CGRect, block: CGFloat,
                         edges: EBookTableBorders.Insets = .init(), measure: Bool) throws -> BoxLayout {
                var flow = rect
                if !axes.vertical { flow.size.height = frame.height }
                return try box(element, flow: flow, containing: containing, clip: clip, link: link, resources: resources,
                               parentOpacity: opacity, cellBlockSize: measure ? 0 : block, cellInsets: edges,
                               measureOnly: measure, parentMode: axes.mode, fixedBlock: fixedBlock)
            }
            func trackSpan(_ tracks: [CGFloat], _ span: Range<Int>, spacing: CGFloat) -> Range<CGFloat> {
                let start = tracks[span.lowerBound] + CGFloat(span.lowerBound + 1) * spacing
                let end = tracks[span.upperBound] + CGFloat(span.upperBound) * spacing
                return start..<max(start, end)
            }
            func measureCell(_ element: EBookChapter.Element, inline: CGFloat,
                             edges: EBookTableBorders.Insets = .init()) throws -> CGFloat {
                let budget = axes.vertical ? max(size.width, frame.width) : frame.height
                let available = axes.transpose(CGSize(width: inline, height: budget))
                let box = try cellBox(element, in: CGRect(origin: frame.origin, size: available),
                                      block: 0, edges: edges, measure: true)
                return axes.transpose(box.boxSize).height
            }
            let captionInline = inlineSize + totalInsets.width
            let captionBlock = try table.caption.map { try measureCell($0, inline: captionInline) } ?? 0
            let captionSide = table.caption.flatMap { inheritedTableProperty("caption-side", at: $0, style: css.declarations(for: $0)) }
            let captionAtEnd = captionSide == "bottom" || captionSide == "block-end"
            let captionBefore = captionAtEnd ? 0 : captionBlock
            let captionAfter = captionAtEnd ? captionBlock : 0
            let blocks = try table.cells.map { cell in
                let span = trackSpan(columns, cell.columns, spacing: borders.spacing.width)
                let block = try measureCell(cell.element, inline: span.upperBound - span.lowerBound, edges: borders.insets(for: cell))
                return max(0, block - CGFloat(cell.rowSpan - 1) * borders.spacing.height)
            }
            let dimension = axes.vertical ? "width" : "height"
            let requested = table.rows.map { row in
                let style = css.declarations(for: row)
                return max(0, length(style[dimension] ?? style["block-size"] ?? row.attributes[dimension], relative: minimumBlock) ?? 0)
            }
            var rows = EBookTableLayout.rowEdges(for: table, startingAt: captionBefore, requested: requested, cellHeights: blocks)
            let gaps = CGFloat(table.rowCount + 1) * borders.spacing.height
            let gridMinimum = axes.vertical ? minimumBlock : max(0, minimumBlock - captionBlock)
            let currentGrid = rows.last! - captionBefore + gaps
            let extra = max(0, gridMinimum - currentGrid) / CGFloat(table.rowCount)
            for index in rows.indices { rows[index] += CGFloat(index) * extra }
            let gridEnd = rows.last! + gaps
            let logicalSize = CGSize(width: inlineSize, height: gridEnd + captionAfter)
            let resultSize = axes.transpose(logicalSize)
            func physical(inline: CGFloat, block: CGFloat, inlineExtent: CGFloat, blockExtent: CGFloat) -> CGRect {
                axes.physical(CGRect(x: inline, y: block, width: inlineExtent, height: blockExtent),
                              in: logicalSize, at: frame.origin)
            }
            let grid = physical(inline: -inlineBefore, block: captionBefore - blockBefore,
                                inlineExtent: captionInline, blockExtent: gridEnd - captionBefore + totalInsets.height)
            guard !measureOnly else { return (resultSize, grid, []) }

            var paint: [BoxPaint] = []
            if let caption = table.caption {
                let rect = physical(inline: -inlineBefore, block: captionAtEnd ? gridEnd + blockAfter : -blockBefore,
                                    inlineExtent: captionInline, blockExtent: captionBlock)
                paint += try cellBox(caption, in: rect, block: captionBlock, measure: false).paint
            }
            for row in table.rows.indices {
                let style = css.declarations(for: table.rows[row])
                if style["visibility"] != "hidden", let fill = EBookCSSColor.resolve(style["background-color"]), fill.alpha > 0 {
                    let span = trackSpan(rows, row..<row + 1, spacing: borders.spacing.height)
                    let rect = physical(inline: borders.spacing.width, block: span.lowerBound,
                                        inlineExtent: inlineSize - 2 * borders.spacing.width, blockExtent: span.upperBound - span.lowerBound)
                    var layer = Layer(content: .fill(fill, rect), clip: clip, link: nil)
                    layer.pointerRegion = .paths(fill: CGPath(rect: rect, transform: nil), rule: .winding)
                    paint.append(BoxPaint(phase: .background, layers: [layer]))
                }
            }
            func appendPaints(_ paints: [EBookTableBorders.Paint]) {
                let layers: [Layer] = paints.compactMap { path, color in
                    guard path.boundingBoxOfPath.intersects(clip) else { return nil }
                    let fill = Vector.Paint(path: path, source: .color(color))
                    var layer = Layer(content: .vector(Vector(fill: fill, stroke: nil, fillRule: .winding, order: [.fill])),
                                      clip: clip, link: nil)
                    layer.pointerRegion = .content
                    return layer
                }
                if !layers.isEmpty { paint.append(BoxPaint(phase: .background, layers: layers)) }
            }
            for cell in table.cells {
                let inline = trackSpan(columns, cell.columns, spacing: borders.spacing.width)
                let block = trackSpan(rows, cell.rows, spacing: borders.spacing.height)
                let blockSize = block.upperBound - block.lowerBound
                let rect = physical(inline: inline.lowerBound, block: block.lowerBound,
                                    inlineExtent: inline.upperBound - inline.lowerBound, blockExtent: blockSize)
                paint += try cellBox(cell.element, in: rect, block: blockSize, edges: borders.insets(for: cell), measure: false).paint
                appendPaints(borders.separatePaints(in: rect, cell: cell))
            }
            if borders.collapses {
                appendPaints(borders.collapsedPaints(columns: columns, rows: rows, logicalSize: logicalSize, origin: frame.origin))
            } else {
                appendPaints(borders.separatePaints(in: grid))
            }
            return (resultSize, grid, paint)
        }

        /**
         * @brief 将字符串中的连续空白压缩为单个空格并去除首尾空白，空串返回 `nil`。
         *
         * @param value 原始标签字符串。
         * @return 归一化后的非空字符串；仅含空白时返回 `nil`。
         */
        private static func normalizedLabel(_ value: String) -> String? {
            let normalized = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return normalized.isEmpty ? nil : normalized
        }

        /**
         * @brief 为缺失的图像创建替代文本回退图层；若目标矩形过小则自动缩小字号比例以确保至少可见首行。
         *
         * @param text 替代文案属性字符串。
         * @param rect 目标局部绘制矩形。
         * @param transform 应用于局部矩形的仿射变换，默认为单位矩阵。
         * @param clip 页面空间裁切矩形。
         * @param link 关联的超链接目标。
         * @return 构造好的 `.imageAlternative` 图层；矩形不可见或变换奇异时返回 `nil`。
         */
        private func alternativeLayer(_ text: NSAttributedString, rect: CGRect,
                                             transform: CGAffineTransform = .identity, clip: CGRect,
                                             link: EBookChapter.Link?) throws -> Layer? {
            guard rect.width > 0, rect.height > 0, clip.intersects(rect.applying(transform)),
                  (transform.a * transform.d - transform.b * transform.c) != 0 else { return nil }
            if let hb {
                let body = try EBookHBText(text, embedded: [], mode: .horizontal, resources: hb.fonts)
                let setter = try body.setter(0..<text.length, extent: rect.width)
                let scale = min(1, rect.height / max(1, setter.lines.first.map { $0.origin.y + $0.descent + $0.leading + 1 } ?? 1))
                let size = CGSize(width: rect.width / scale, height: rect.height / scale)
                let rows = try setter.frame(capacity: size.height).lines
                let map = CGAffineTransform(scaleX: scale, y: scale)
                    .concatenating(.init(translationX: rect.minX, y: rect.minY)).concatenating(transform)
                let alternate = ImageAlternative(frame: nil, rows: rows, size: size, transform: map)
                return Layer(content: .imageAlternative(alternate), clip: clip, link: link)
            }
            #if !EBOOK_HB_ONLY
            let setter = CTFramesetterCreateWithAttributedString(text)
            func frame(in size: CGSize) -> CTFrame {
                CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: CGRect(origin: .zero, size: size), transform: nil), nil)
            }
            var size = rect.size
            var rendered = frame(in: size)
            var scale: CGFloat = 1
            if CTFrameGetVisibleStringRange(rendered).length == 0 {
                let line = CTLineCreateWithAttributedString(text)
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                scale = min(1, rect.height / max(1, ascent + descent + leading + 1))
                guard scale > 0 else { return nil }
                size = CGSize(width: rect.width / scale, height: rect.height / scale)
                guard size.width.isFinite, size.height.isFinite else { return nil }
                rendered = frame(in: size)
            }
            let placement = CGAffineTransform(scaleX: scale, y: scale)
                .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)).concatenating(transform)
            let alternate = ImageAlternative(frame: rendered, size: size, transform: placement)
            return Layer(content: .imageAlternative(alternate), clip: clip, link: link)
            #else
            return nil
            #endif
        }

        /**
         * @brief 判断元素的 `background-attachment: fixed` 是否应以整页画布作为定位基准。
         *
         * 按 CSS Transforms 规范，若元素或其任意祖先存在 CSS 变换，则固定背景退化为相对局部包含块定位。
         *
         * @param element 目标章节元素。
         * @return 祖先链上无变换时返回 `true`。
         */
        private func usesPageBackgroundPositioning(_ element: EBookChapter.Element) -> Bool {
            for depth in 1..<(element.path.count + 1) {
                guard let ancestor = textLayout.chapter.element(at: Array(element.path.prefix(depth))) else { continue }
                if transformValue(css.svgDeclarations(for: ancestor)) != nil { return false }
            }
            return true
        }

        /**
         * @brief 解析 CSS 四边简写及单边长度属性（如 `margin` 或 `padding`）。
         *
         * @param key 属性基名（`"margin"` 或 `"padding"`）。
         * @param style 样式声明字典。
         * @param width 百分比长度的参考宽度。
         * @param em 当前字体字号。
         * @return 上、右、下、左四边的解析长度元组。
         */
        private func edges(_ key: String, style: [String: String], width: CGFloat, em: CGFloat)
            -> (top: CGFloat, right: CGFloat, bottom: CGFloat, left: CGFloat) {
            let values = style[key]?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
            let top = values.first
            let right = values.dropFirst().first ?? top
            func edge(_ side: String, _ fallback: String?) -> CGFloat {
                length(style["\(key)-\(side)"] ?? fallback, relative: width, em: em) ?? 0
            }
            return (edge("top", top), edge("right", right), edge("bottom", values.dropFirst(2).first ?? top),
                    edge("left", values.dropFirst(3).first ?? right))
        }

        /**
         * @brief 将根 `<svg>` 元素及其子树合成为有序固定版面图层列表。
         *
         * @param element 根 `<svg>` 元素。
         * @param rect `<svg>` 元素在页面中占据的目标视口矩形。
         * @param clip 当前裁切矩形。
         * @param link 继承的超链接目标。
         * @param resources 外部资源与范围映射回调集。
         * @param stretchesViewBox 是否忽略宽高比强制拉伸 `viewBox` 填满 `rect`，默认为 `false`。
         * @param parentOpacity 父级继承的不透明度，默认为 `1`。
         * @param compositedByBox 不透明度、混合与隔离是否已由外层 HTML 盒模型统一合成，默认为 `false`。
         * @return 生成的 SVG 绘制图层列表。
         * @throws 资源超限或任务取消时抛出错误。
         */
        func svg(_ element: EBookChapter.Element, in rect: CGRect, clip: CGRect,
                 link: EBookChapter.Link?, resources: Resources, stretchesViewBox: Bool = false,
                 parentOpacity: CGFloat = 1, compositedByBox: Bool = false) throws -> [Layer] {
            let direction = clips.rightToLeft(element, style: css.svgDeclarations(for: element)) ? "rtl" : "ltr"
            return try svgNode(element, transform: .identity, clip: clip,
                           inherited: ["fill": "black", "stroke": "none", "direction": direction], link: link,
                           viewport: rect.size, resources: resources, parentOpacity: parentOpacity,
                           rootViewport: (rect, stretchesViewBox, compositedByBox))
        }

        /**
         * @brief 递归解析并合成单个 SVG 元素节点及其后代。
         *
         * 统一处理 `<svg>`/`<symbol>` 视口变换、`<use>` 跨文档实例化、`<foreignObject>` 嵌套 HTML、
         * `<image>` 替换与回退文案、SVG 文本排版、矢量形状与标记绘制，以及节点级裁剪、蒙版、滤镜与合成组。
         * 当 `geometry` 非 `nil` 时以纯几何测量模式运行，仅累积填充与描边轮廓而不生成图层。
         *
         * @param element 当前处理的 SVG 元素。
         * @param transform 从父 SVG 空间到页面空间的累计仿射变换。
         * @param clip 页面空间矩形裁切区。
         * @param inherited 从祖先传递的 SVG 继承样式。
         * @param inheritedLink 从祖先继承的超链接目标。
         * @param parentViewport 父级 SVG 视口尺寸。
         * @param resources 外部资源回调集合。
         * @param needsGeometry 是否为祖先的 `objectBoundingBox` 保留图层的原始几何信息。
         * @param parentOpacity 父级继承的不透明度。
         * @param resourceChain 已展开的外部/引用资源链（用于防环路和深度限制）。
         * @param isMaskSource 当前是否作为 `<mask>` 源内容渲染。
         * @param rootViewport 若为最外层 `<svg>`，传入宿主目标框及合成标志。
         * @param parentViewBox 父级生效的 `viewBox` 矩形。
         * @param isMarkerSource 当前是否作为 `<marker>` 源内容渲染。
         * @param markerClip 由 `<marker>` 视口预先生成的裁切路径。
         * @param contextPaint 用于解析 `context-fill`/`context-stroke` 的宿主回调。
         * @param instance 若位于 `<use>` 影子子树中，携带实例化上下文。
         * @param geometry 可选的几何收集器；非 `nil` 时仅收集对象边界不产出图层。
         * @return 当前子树生成的有序绘制图层列表。
         * @throws 资源节点超限或任务取消时抛出错误。
         */
        private func svgNode(_ element: EBookChapter.Element, transform: CGAffineTransform, clip: CGRect,
                             inherited: [String: String], link inheritedLink: EBookChapter.Link?,
                             viewport parentViewport: CGSize, resources: Resources, needsGeometry: Bool = false,
                             parentOpacity: CGFloat = 1, resourceChain: Set<EBookReference> = [], isMaskSource: Bool = false,
                             rootViewport: (frame: CGRect, stretchesViewBox: Bool, compositedByBox: Bool)? = nil,
                             parentViewBox: CGRect? = nil, isMarkerSource: Bool = false, markerClip: CGPath? = nil,
                             contextPaint: ContextPaint? = nil, instance: UseInstance? = nil,
                             measuring geometry: SVGObjectGeometry? = nil) throws -> [Layer] {
            try Task.checkCancellation()
            if !resourceChain.isEmpty { try resources.consumeResourceNode() }
            let declarations = css.svgDeclarations(for: element, instanceRoot: instance?.root,
                                                   instanceVariables: instance?.variables ?? [:],
                                                   instancePathData: instance?.pathData)
            var style = svgProperties(element, css: declarations, inherited: inherited)
            let instanceRoot = instance?.root == element.path
            let isSymbol = element.name == "symbol"
            if instanceRoot, instance?.nonScalingStroke == true { style["vector-effect"] = "non-scaling-stroke" }
            guard !isSymbol || instanceRoot,
                  isMaskSource || isMarkerSource || isSymbol || style["display"] != "none",
                  isMaskSource || element.name != "mask",
                  isMarkerSource || element.name != "marker",
                  !["title", "desc", "metadata", "defs", "stop", "clippath", "filter", "pattern", "view"].contains(element.name),
                  !EBookSVGGradients.elementNames.contains(element.name) else { return [] }
            let link = (staticResource ? nil : element.link) ?? inheritedLink
            let visible = svgVisibility(style["visibility"])
            let events = SVGPointerEvents.resolve(style["pointer-events"])
            let opacity = svgOpacity(style["opacity"], inheriting: parentOpacity) ?? 1
            var viewBox = parentViewBox ?? CGRect(origin: .zero, size: parentViewport)
            let em = style["transform"] == nil && element.name != "foreignobject" ? 16 : filterStyle(for: element).em
            let embeddedFrame = element.name == "foreignobject" ? foreignViewport(style, viewport: viewBox.size, em: em) : nil
            let naturalImageSize = element.name == "image" && !staticResource ? element.image.flatMap(resources.imageSize) : nil
            let imageFrame = element.name == "image" ? svgImageViewport(style, viewport: viewBox.size, natural: naturalImageSize) : nil
            let isTextRoot = EBookMarkup.svgTextRoots.contains(element.name)
            let typography = isTextRoot ? instance.map {
                EBookTypography.SVGInstance.use(root: $0.root, ancestors: $0.ancestors, variables: $0.variables)
            } : nil
            let objectBox = svgObjectTransformBox(style)
            var textGeometry: [Layer]?
            if isTextRoot, objectBox != nil || geometry != nil {
                textGeometry = try textLayout.layers(for: element, style: style, transform: .identity, clip: .infinite,
                    link: nil, viewport: viewBox.size, viewBox: viewBox, opacity: opacity, instance: typography,
                    instanceRoot: instance?.root, instanceVariables: instance?.variables ?? [:])
            }

            func childLayers(transform: CGAffineTransform, clip: CGRect, view: CGRect, needsGeometry: Bool,
                             measuring geometry: SVGObjectGeometry? = nil) throws -> [Layer] {
                let childPaint = style.filter { svgCarriedStyles.contains($0.key) }
                var childInstance = instance
                childInstance?.ancestors.append((element, declarations))
                var layers: [Layer] = []
                for child in children[element.path, default: []] {
                    layers += try svgNode(child, transform: transform, clip: clip, inherited: childPaint, link: link,
                        viewport: view.size, resources: resources, needsGeometry: needsGeometry, parentOpacity: opacity,
                        resourceChain: resourceChain, parentViewBox: view, contextPaint: contextPaint,
                        instance: childInstance, measuring: geometry)
                }
                return layers
            }

            typealias InstanceRenderer = (CGAffineTransform, CGRect, Bool, SVGObjectGeometry?) throws -> [Layer]
            func referencedInstance() throws -> (translation: CGAffineTransform, render: InstanceRenderer)? {
                guard let target = useTarget(style["href"], from: element, in: textLayout.chapter,
                                             resources: textLayout.svgResources),
                      resourceChain.count < 32, !resourceChain.contains(target.reference) else { return nil }
                let translation = CGAffineTransform(translationX: svgGeometryLength(style["x"], relative: viewBox.width) ?? 0,
                                                    y: svgGeometryLength(style["y"], relative: viewBox.height) ?? 0)
                let composer = if let scope = target.scope { try resources.resourceComposer(scope) } else { self }
                let variables = css.computedVariables(for: element, instanceRoot: instance?.root,
                                                      instanceVariables: instance?.variables ?? [:])
                var inherited = style.filter { svgCarriedStyles.contains($0.key) }
                let frame: CGRect?
                if target.element.name == "svg" || target.element.name == "symbol" {
                    let own = svgProperties(target.element, css: composer.css.svgDeclarations(for: target.element,
                        instanceRoot: target.element.path, instanceVariables: variables),
                                            inherited: inherited)
                    guard let viewport = useViewport(style, for: own, in: viewBox.size), !viewport.isEmpty else { return nil }
                    frame = viewport
                } else { frame = nil }
                let ancestors = instance?.ancestors ?? (0..<element.path.count).compactMap { depth -> EBookTypography.SVGAncestor? in
                    guard let ancestor = textLayout.chapter.element(at: Array(element.path.prefix(depth))) else { return nil }
                    return (ancestor, css.svgDeclarations(for: ancestor))
                }
                var hostDeclarations = declarations
                var paintScopes = instance?.paintScopes ?? [:]
                if target.scope != nil {
                    // Keep inherited URL paints in the document that supplied the value.
                    for key in ["fill", "stroke"] {
                        guard let value = inherited[key], paintScopes[value] == nil,
                              EBookCSS.address(in: value[...]) != nil else { continue }
                        let token = "url(about:synomancer-svg-paint-\(paintScopes.count))"
                        paintScopes[token] = PaintScope(value: value, composer: self)
                        inherited[key] = token
                        hostDeclarations[key] = token
                    }
                }
                let clone = UseInstance(root: target.element.path, ancestors: ancestors + [(element, hostDeclarations)], frame: frame,
                                        nonScalingStroke: style["vector-effect"] == "non-scaling-stroke", paintScopes: paintScopes,
                                        variables: variables, pathData: style["d"])
                let instanceView = viewBox
                return (translation, { transform, clip, needsGeometry, measuring in
                    try composer.svgNode(target.element, transform: transform, clip: clip, inherited: inherited, link: link,
                        viewport: instanceView.size, resources: resources, needsGeometry: needsGeometry, parentOpacity: opacity,
                        resourceChain: resourceChain.union([target.reference]), parentViewBox: instanceView, contextPaint: contextPaint,
                        instance: clone, measuring: measuring)
                })
            }

            let use = element.name == "use" && objectBox != nil ? try referencedInstance() : nil
            let referenceBox: CGRect?
            var containerGeometry: SVGObjectGeometry?
            if let objectBox, use != nil || Self.isTransformGroup(element) {
                let measured = SVGObjectGeometry(includesStroke: objectBox == .stroke || geometry?.includesStroke == true)
                if let use {
                    _ = try use.render(use.translation, .infinite, false, measured)
                } else {
                    _ = try childLayers(transform: .identity, clip: .infinite, view: viewBox, needsGeometry: false, measuring: measured)
                }
                containerGeometry = measured
                referenceBox = measured.bounds(includingStroke: objectBox == .stroke)
            } else if let objectBox, let textGeometry {
                referenceBox = try textLayout.bounds(of: textGeometry, in: viewBox.size, includingStroke: objectBox == .stroke)
            } else {
                referenceBox = imageFrame
            }
            guard let local = svgTransform(element, style: style, view: viewBox, em: em,
                                           cssTransform: declarations["transform"] != nil, outerFrame: rootViewport?.frame,
                                           shape: embeddedFrame.map { CGPath(rect: $0, transform: nil) },
                                           referenceBox: referenceBox, pageViewport: resources.pageViewport) else { return [] }
            var map = local.concatenating(transform)
            let determinant = map.a * map.d - map.b * map.c
            guard determinant.isFinite, determinant != 0 else { return [] }
            var viewportClip = markerClip
            var clip = clip
            if element.name == "svg" || isSymbol {
                guard let frame = rootViewport?.frame ?? (instanceRoot ? instance?.frame : nil) ?? nestedViewport(style, in: parentViewport),
                      let local = SVGViewport(element, frame: frame, stretchesViewBox: rootViewport?.stretchesViewBox == true,
                                              view: element.path.isEmpty ? rootView : nil) else { return [] }
                if isSymbol {
                    func offset(_ value: String?, origin: CGFloat, extent: CGFloat, start: String, end: String,
                                scale: CGFloat, translation: CGFloat, frameOrigin: CGFloat) -> CGFloat {
                        guard let value else { return 0 }
                        let coordinate: CGFloat?
                        switch value {
                        case start: coordinate = origin
                        case "center": coordinate = origin + extent / 2
                        case end: coordinate = origin + extent
                        default: coordinate = length(value, relative: extent).map { $0 + (value.hasSuffix("%") ? origin : 0) }
                        }
                        return coordinate.map { $0 * scale + translation - frameOrigin } ?? 0
                    }
                    let x = offset(style["refX"] ?? style["refx"], origin: local.bounds.minX, extent: local.bounds.width,
                                   start: "left", end: "right", scale: local.transform.a,
                                   translation: local.transform.tx, frameOrigin: frame.minX)
                    let y = offset(style["refY"] ?? style["refy"], origin: local.bounds.minY, extent: local.bounds.height,
                                   start: "top", end: "bottom", scale: local.transform.d,
                                   translation: local.transform.ty, frameOrigin: frame.minY)
                    map = CGAffineTransform(translationX: -x, y: -y).concatenating(map)
                }
                if rootViewport != nil, map.isIdentity {
                    clip = clip.intersection(frame)
                } else if rootViewport != nil || !["visible", "auto", "initial", "unset"].contains(style["overflow"] ?? "hidden") {
                    // The viewport clip is in the parent space, before the viewBox fits the artwork.
                    var frameTransform = map
                    viewportClip = CGPath(rect: frame, transform: &frameTransform)
                }
                viewBox = local.bounds
                map = local.transform.concatenating(map)
                let determinant = map.a * map.d - map.b * map.c
                guard determinant.isFinite, determinant != 0,
                      [map.a, map.b, map.c, map.d, map.tx, map.ty].allSatisfy(\.isFinite) else { return [] }
            }
            let viewport = viewBox.size
            let usesObjectBounds = clips.usesObjectBounds(style["clip-path"]) || masks.needsObjectBounds(style)
                || EBookSVGFilters.usesFilter(style["filter"])
            let retainGeometry = needsGeometry || usesObjectBounds
            func finish(_ content: [Layer], in clipSpace: CGAffineTransform) throws -> [Layer] {
                var layers = content
                var groupClip = viewportClip
                let objectBounds: CGRect
                var strokeBounds: CGRect = .null
                if usesObjectBounds {
                    let local = clipSpace.inverted()
                    objectBounds = layers.compactMap(\.objectGeometry).reduce(CGRect.null) { bounds, shape in
                        bounds.union(EBookSVGClips.map(shape.path, through: shape.transform.concatenating(local)).boundingBoxOfPath)
                    }
                    strokeBounds = objectBounds
                    for layer in layers {
                        if case .vector(let vector) = layer.content, let stroke = vector.stroke?.path {
                            strokeBounds = strokeBounds.union(EBookSVGClips.map(stroke, through: local).boundingBoxOfPath)
                        }
                    }
                } else {
                    objectBounds = .null
                }
                let clipGeometry = EBookMaskImage.Geometry.svg(fill: objectBounds, stroke: strokeBounds, viewport: viewBox)
                if let source = style["clip-path"], source != "none",
                   let path = try clipPath(for: source, bounds: objectBounds, viewport: viewport,
                                           transform: clipSpace, geometry: clipGeometry, em: filterStyle(for: element).em,
                                           rightToLeft: style["direction"] == "rtl", resources: resources) {
                    groupClip = groupClip.map { $0.intersection(path) } ?? path
                }
                if let path = groupClip {
                    for index in layers.indices {
                        layers[index].intersectClip(path)
                    }
                }
                if instance == nil, EBookFixedPage.isGraphicFragment(element), resources.recordsAnchor(for: element) {
                    for index in layers.indices { layers[index].anchorPaths.append(element.path) }
                }
                if instance == nil, !staticResource, resources.accessibilityArtworkPaths.contains(element.path) {
                    for index in layers.indices { layers[index].accessibilityArtworkPaths.append(element.path) }
                }
                if !visible, !layers.contains(where: \.svgVisible) { return layers }
                let geometry = EBookMaskImage.Geometry.svg(fill: objectBounds, stroke: strokeBounds,
                                                                viewport: CGRect(origin: .zero, size: viewport))
                let groupMask = try svgMask(style, bounds: objectBounds, geometry: geometry, viewport: viewport, transform: clipSpace,
                                            clip: clip, resources: resources, chain: resourceChain)
                let filter: EBookSVGFilters.Plan?
                if EBookSVGFilters.usesFilter(style["filter"]) {
                    let local = clipSpace.inverted()
                    let ink = layers.reduce(strokeBounds) { bounds, layer in
                        bounds.union(layer.filterInkBounds.applying(local))
                    }
                    let filterStyle = filterStyle(for: element)
                    filter = try filters.plan(for: style["filter"], bounds: objectBounds, ink: ink, viewport: viewport,
                                          transform: clipSpace, clip: clip, em: filterStyle.em, color: filterStyle.color) { image, frame, viewport, map in
                        try filterArtwork(image, in: frame, viewport: viewport, transform: map,
                                          owner: element, resources: resources, chain: resourceChain)
                    }
                } else { filter = nil }
                let compositedByBox = rootViewport?.compositedByBox == true
                let blend = compositedByBox ? .normal : EBookCSS.blendMode(style["mix-blend-mode"]) ?? .normal
                let isolates = !compositedByBox && style["isolation"]?.lowercased() == "isolate"
                Layer.composite(compositedByBox ? 1 : opacity, clip: groupClip, mask: groupMask, filter: filter, blendMode: blend,
                                isolate: isolates, layers: &layers, in: layers.indices)
                return layers
            }
            if let geometry, let containerGeometry {
                geometry.fill.addPath(containerGeometry.fill, transform: map)
                geometry.stroke.addPath(containerGeometry.stroke, transform: map)
                return []
            }
            if element.name == "use" {
                guard let use = try use ?? referencedInstance() else { return [] }
                let position = use.translation.concatenating(map)
                let content = try use.render(position, clip, retainGeometry, geometry)
                if geometry != nil { return [] }
                return try finish(content, in: position)
            }
            if let geometry {
                if let textGeometry {
                    try textLayout.appendGeometry(of: textGeometry, in: viewport, transform: map, to: geometry)
                } else if let frame = embeddedFrame ?? imageFrame {
                    geometry.fill.addRect(frame, transform: map)
                } else if let vector = svgShape(element, viewport: viewport, attributes: style) {
                    geometry.fill.addPath(vector, transform: map)
                    if geometry.includesStroke, let stroke = strokeOutline(vector, style: style, transform: map,
                        viewport: viewport, em: em, includesDashPattern: false) {
                        geometry.stroke.addPath(stroke.path, transform: stroke.inHostSpace ? .identity : map)
                    }
                } else {
                    _ = try childLayers(transform: map, clip: clip, view: viewBox, needsGeometry: false, measuring: geometry)
                }
                return []
            }
            if isTextRoot {
                var layers = try textLayout.layers(for: element, style: style, transform: map, clip: clip, link: link,
                                                  viewport: viewport, viewBox: viewBox, opacity: opacity, instance: typography,
                                                  instanceRoot: instance?.root,
                                                  instanceVariables: instance?.variables ?? [:]) { value, color, bounds, ink, opacity in
                    try resolveSVGPaint(value, color: color, bounds: bounds, ink: ink, opacity: opacity, viewport: viewBox,
                                        transform: map, resources: resources, chain: resourceChain, contextPaint: contextPaint,
                                        inheritedScope: instance?.paintScopes[value])
                }
                if retainGeometry || instance != nil {
                    for index in layers.indices {
                        guard case .positionedText(let positioned) = layers[index].content else { continue }
                        let (cell, transform) = positioned.cellOutline
                        if retainGeometry { layers[index].objectGeometry = (cell, transform) }
                        if instance != nil {
                            layers[index].content = .graphicText(positioned, cell: EBookSVGClips.map(cell, through: transform))
                        }
                    }
                }
                return try finish(layers, in: map)
            }
            if element.name == "foreignobject" {
                guard let frame = embeddedFrame, !frame.isEmpty else { return [] }
                let local = CGRect(origin: .zero, size: frame.size)
                var transform = CGAffineTransform(translationX: frame.minX, y: frame.minY).concatenating(map)
                let transformedFrame = CGPath(rect: local, transform: &transform)
                let clipsContents = style["overflow"] != "visible"
                if clipsContents {
                    viewportClip = viewportClip.map { $0.intersection(transformedFrame) } ?? transformedFrame
                }
                let localClip = clipsContents ? local : clip.applying(transform.inverted())
                guard !localClip.isEmpty else { return [] }
                let composer = Composer(textLayout: textLayout, children: children, size: frame.size, gradients: gradients,
                                        patterns: patterns, markers: markers, clips: clips, masks: masks, filters: filters,
                                        staticResource: staticResource)
                let content = try composer.box(element, flow: local, containing: local, clip: localClip, link: link,
                                               resources: resources, parentOpacity: opacity, embeddedRoot: true).layers
                let ink = content.reduce(CGRect.null) { $0.union($1.paintBounds) }
                let embedded = Embedded(transform: transform, bounds: ink, selectable: instance == nil && visible, layers: content)
                var layer = Layer(content: .embedded(embedded), clip: clip, link: link)
                layer.svgVisible = visible
                layer.pointerRegion = events.admits(visible: visible)
                    ? .paths(fill: transformedFrame, rule: .winding) : .excluded
                if retainGeometry { layer.objectGeometry = (CGPath(rect: frame, transform: nil), map) }
                return try finish([layer], in: map)
            }
            if element.name == "image" {
                guard !staticResource, let viewport = imageFrame else { return [] }
                guard let ref = element.image, let natural = naturalImageSize else {
                    let labels = children[element.path, default: []].filter { ["title", "desc"].contains($0.name) }
                        .map { source.substring(with: NSRange($0.range)) }.compactMap(Self.normalizedLabel)
                    let value = element.attributes["aria-label"].flatMap(Self.normalizedLabel) ?? labels.first
                    guard let value, var alternate = try alternativeLayer(resources.alternativeText(value, element.range.lowerBound),
                        rect: viewport, transform: map, clip: clip, link: link) else { return [] }
                    alternate.svgVisible = visible
                    alternate.pointerRegion = events.admits(visible: visible) ? .content : .excluded
                    if retainGeometry { alternate.objectGeometry = (CGPath(rect: viewport, transform: nil), map) }
                    return try finish([alternate], in: map)
                }
                let fit = style["object-fit"]
                let position = style["object-position"]
                let drawing: CGRect
                if fit != nil || position != nil {
                    let intrinsic = resources.intrinsicSize(of: ref, natural: natural)
                    let concrete = placeImage(intrinsic, in: viewport, fit: fit, position: position,
                                              em: filterStyle(for: element).em, viewport: resources.pageViewport,
                                              rightToLeft: style["direction"] == "rtl")
                    drawing = intrinsic.ratio.map { fitSVG(CGSize(width: $0, height: 1), into: concrete,
                                                           attributes: element.attributes) } ?? concrete
                } else {
                    drawing = resources.svgImageHasAspectRatio(ref)
                        ? fitSVG(natural, into: viewport, attributes: element.attributes) : viewport
                }
                let localClip = style["overflow"] == "visible" ? nil : viewport
                let image = PositionedImage(reference: ref, rect: drawing, transform: map, clip: localClip,
                                            sampling: EBookImageSampling.resolve(style["image-rendering"]) ?? .auto)
                var layer = Layer(content: .positionedImage(image), clip: clip, link: link)
                layer.svgVisible = visible
                if !events.admits(visible: visible) {
                    layer.pointerRegion = .excluded
                } else if events == .boundingBox {
                    layer.pointerRegion = .paths(fill: EBookSVGClips.map(CGPath(rect: viewport, transform: nil), through: map),
                                                 rule: .winding)
                } else {
                    layer.pointerRegion = .content
                }
                if retainGeometry { layer.objectGeometry = (CGPath(rect: viewport, transform: nil), map) }
                return try finish([layer], in: map)
            }
            let definitions = EBookSVGMarkers.properties.compactMap { key in
                markers.definition(for: style[key]).map { (key, $0) }
            }
            let markerPath = definitions.isEmpty ? nil : EBookSVGMarkers.Path()
            let vector = svgShape(element, viewport: viewport, attributes: style, markers: markerPath)
            var layers: [Layer] = []
            if let vector, !vector.isEmpty || markerPath != nil {
                let bounds = vector.boundingBoxOfPath
                func source(_ key: String, ink: CGRect, opacity: CGFloat, chain: Set<EBookReference>) throws -> Vector.Paint.Source? {
                    guard let value = style[key] else { return nil }
                    return try resolveSVGPaint(value, color: style["color"], bounds: bounds, ink: ink,
                                               opacity: opacity, viewport: viewBox, transform: map, resources: resources,
                                               chain: chain, contextPaint: contextPaint, inheritedScope: instance?.paintScopes[value])
                }
                let (drawing, region) = try svgVector(vector, style: style, transform: map, viewport: viewport,
                                                      visible: visible, events: events) { key, ink, opacity in
                    try source(key, ink: ink, opacity: opacity, chain: resourceChain)
                }
                var painting = drawing
                if let markerPath {
                    let determinant = map.a * map.d - map.b * map.c
                    if determinant.isFinite, determinant != 0 {
                        let inverse = map.inverted()
                        let width = strokeWidth(style, viewport: viewport)
                        var artwork: [Layer] = []
                        for vertex in markerPath.vertices() {
                            guard let definition = definitions.first(where: { $0.0 == vertex.property })?.1 else { continue }
                            artwork += try marker(definition, at: vertex, width: width, viewport: viewport, transform: map,
                                                  nonScalingStroke: style["vector-effect"] == "non-scaling-stroke",
                                                  clip: clip, resources: resources, chain: resourceChain) { key, ink, opacity, chain in
                                try source(key, ink: ink.applying(inverse), opacity: opacity, chain: chain)
                            }
                        }
                        let markerBounds = artwork.reduce(CGRect.null) { $0.union($1.paintBounds) }
                        if !markerBounds.isEmpty {
                            painting.markers = artwork
                            painting.markerBounds = markerBounds
                        }
                    }
                }
                var layer = Layer(content: .vector(painting), clip: clip, link: link)
                func nodeID(_ path: [Int]) -> String { path.map(String.init).joined(separator: "/") }
                let chain = instance?.ancestors.compactMap { $0.0.name == "use" ? nodeID($0.0.path) : nil }
                layer.svgNode = .init(source: textLayout.chapter.reference.path, node: nodeID(element.path),
                                      useChain: chain ?? [])
                layer.svgVisible = visible
                layer.pointerRegion = region
                if retainGeometry { layer.objectGeometry = (vector, map) }
                layers.append(layer)
            }
            layers += try childLayers(transform: map, clip: clip, view: viewBox, needsGeometry: retainGeometry)
            return try finish(layers, in: map)
        }

        /**
         * @brief 判断 SVG 元素是否属于容器分组（`<g>` 或 `<a>`），用于在 `transform-box: fill-box/stroke-box` 时测量子元素合并几何。
         *
         * @param element 目标 SVG 元素。
         * @return 元素为 `<g>` 或 `<a>` 时返回 `true`。
         */
        fileprivate static func isTransformGroup(_ element: EBookChapter.Element) -> Bool {
            element.name == "g" || element.name == "a"
        }

        /**
         * @brief 在指定路径顶点处实例化单个 `<marker>` 定义并生成对应的标记图层。
         *
         * @param definition 解析后的标记定义。
         * @param vertex 目标路径顶点位置、方向角与关联属性。
         * @param width 宿主路径的描边宽度（用于 `markerUnits="strokeWidth"` 缩放）。
         * @param viewport 宿主 SVG 视口尺寸。
         * @param transform 宿主路径到页面空间的仿射变换。
         * @param nonScalingStroke 宿主路径是否启用 `non-scaling-stroke`。
         * @param clip 页面裁切矩形。
         * @param resources 外部资源回调集合。
         * @param chain 已访问资源引用链（防循环引用）。
         * @param contextPaint 向标记内部传递的 `context-fill`/`context-stroke` 解析回调。
         * @return 该顶点处生成的标记图层列表。
         * @throws 资源超限或任务取消时抛出错误。
         */
        private func marker(_ definition: EBookSVGMarkers.Definition, at vertex: EBookSVGMarkers.Vertex,
                            width: CGFloat, viewport: CGSize, transform: CGAffineTransform, nonScalingStroke: Bool, clip: CGRect,
                            resources: Resources, chain: Set<EBookReference>, contextPaint: @escaping ContextPaint) throws -> [Layer] {
            guard chain.count < 32, !chain.contains(definition.reference),
                  let size = definition.size(in: viewport),
                  let position = definition.transform(for: vertex, strokeWidth: width, into: transform,
                                                      nonScalingStroke: nonScalingStroke) else { return [] }
            let frame = CGRect(origin: .zero, size: size)
            guard let local = SVGViewport(definition.element, frame: frame, stretchesViewBox: false),
                  let origin = definition.origin(in: local.bounds) else { return [] }
            let reference = origin.applying(local.transform)
            var map = CGAffineTransform(translationX: -reference.x, y: -reference.y)
                .concatenating(position)
            let overflow = definition.style["overflow"] ?? "hidden"
            let pathClip = overflow == "visible" ? nil : CGPath(rect: frame, transform: &map)
            let bounds = clip.intersection(pathClip?.boundingBoxOfPath ?? clip)
            guard !bounds.isEmpty else { return [] }
            let composer = definition.reference.path == textLayout.chapter.reference.path
                ? self : try resources.resourceComposer(definition.scope)
            let inherited = EBookSVGMasks.inheritedPaint(for: definition.element, in: definition.scope, keys: svgInheritedStyles)
            return try composer.svgNode(definition.element, transform: local.transform.concatenating(map), clip: bounds,
                inherited: inherited, link: nil, viewport: local.bounds.size, resources: resources,
                resourceChain: chain.union([definition.reference]), parentViewBox: local.bounds,
                isMarkerSource: true, markerClip: pathClip, contextPaint: contextPaint)
        }

        /**
         * @brief 将 SVG `fill` 或 `stroke` 颜料属性解析为具体的 `Vector.Paint.Source`（图案、渐变、上下文颜料或纯色）。
         *
         * @param value 颜料属性字符串。
         * @param currentColor 当前元素生效的 `color` 属性值。
         * @param bounds 元素自身的对象边界矩形（用于 `objectBoundingBox`）。
         * @param ink 绘制墨迹的局部边界矩形（用于渐变采样范围）。
         * @param opacity 填充或描边不透明度。
         * @param viewport 当前生效的 SVG `viewBox` 矩形。
         * @param transform 从局部空间到页面空间的仿射变换。
         * @param resources 外部资源回调集合。
         * @param chain 已访问的颜料服务器引用链。
         * @param contextPaint 可选的 `context-fill`/`context-stroke` 解析回调。
         * @param inheritedScope 若颜料继承自跨文档 `<use>` 宿主，指定其原始文档作用域。
         * @return 解析得到的颜料源；颜料为 `"none"` 或无法解析时返回 `nil`。
         * @throws 图案合成失败或任务取消时抛出错误。
         */
        private func resolveSVGPaint(_ value: String, color currentColor: String?, bounds: CGRect, ink: CGRect,
                                     opacity: CGFloat, viewport: CGRect, transform: CGAffineTransform, resources: Resources,
                                     chain: Set<EBookReference>, contextPaint: ContextPaint?,
                                     inheritedScope: PaintScope? = nil) throws -> Vector.Paint.Source? {
            if let inheritedScope {
                return try inheritedScope.composer.resolveSVGPaint(inheritedScope.value, color: currentColor, bounds: bounds,
                    ink: ink, opacity: opacity, viewport: viewport, transform: transform, resources: resources,
                    chain: chain, contextPaint: contextPaint)
            }
            var paint = value
            if let address = EBookCSS.address(in: value[...]) {
                if let source = try patternPaint(for: address.url, bounds: bounds, viewport: viewport, transform: transform,
                                                 opacity: opacity, resources: resources, chain: chain)
                    ?? gradients.paint(for: address.url, bounds: bounds, paintBounds: ink, viewport: viewport.size,
                                       opacity: opacity, transform: transform) {
                    return source
                }
                paint = address.rest.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if paint == "context-fill" || paint == "context-stroke" {
                return try contextPaint?(String(paint.dropFirst("context-".count)), ink.applying(transform), opacity, chain)
            }
            let value = EBookCSSColor.isCurrent(paint) ? currentColor ?? "black" : paint
            guard let color = EBookCSSColor.resolve(value) else { return nil }
            return .color(color.copy(alpha: color.alpha * opacity) ?? color)
        }

        /**
         * @brief 解析并合成 SVG `<pattern>` 颜料服务器为平铺图案绘制源。
         *
         * @param address `<pattern>` 的 `url(...)` 目标地址。
         * @param bounds 目标图形的 `objectBoundingBox` 矩形。
         * @param viewport 当前 SVG `viewBox` 矩形。
         * @param transform 目标图形的页面仿射变换。
         * @param opacity 颜料不透明度。
         * @param resources 外部资源回调集合。
         * @param chain 已访问引用链（防止递归图案环路）。
         * @return 合成成功的 `.pattern` 或 `.empty` 颜料源；地址不指向图案定义时返回 `nil`。
         * @throws 子节点合成超限或任务取消时抛出错误。
         */
        private func patternPaint(for address: String, bounds: CGRect, viewport: CGRect, transform: CGAffineTransform,
                                  opacity: CGFloat, resources: Resources, chain: Set<EBookReference>) throws -> Vector.Paint.Source? {
            guard let definition = patterns.definition(for: address, inheritedKeys: svgInheritedStyles, chain: chain) else { return nil }
            guard let tile = definition.tile(in: bounds, viewport: viewport), opacity > 0 else { return .empty }
            let canvas = CGRect(origin: .zero, size: tile.rect.size)
            let contentTransform: CGAffineTransform
            if let viewBox = definition.viewBox {
                guard let viewport = SVGViewport(viewBox, frame: canvas, attributes: definition.attributes) else { return .empty }
                contentTransform = viewport.transform
            } else { contentTransform = tile.contentTransform }
            let composer = definition.scope.chapter.reference.path == textLayout.chapter.reference.path
                ? self : try resources.resourceComposer(definition.scope)
            var layers: [Layer] = []
            for child in definition.scope.children[definition.source.path, default: []] {
                layers += try composer.svgNode(child, transform: contentTransform, clip: canvas, inherited: definition.inherited, link: nil,
                    viewport: tile.contentViewport.size, resources: resources, resourceChain: definition.visited, parentViewBox: tile.contentViewport)
            }
            guard !layers.isEmpty else { return .empty }
            return .pattern(.init(rect: tile.rect, transform: tile.transform.concatenating(transform), layers: layers, opacity: opacity))
        }

        /**
         * @brief 为 SVG `<feImage>` 滤镜基元解析外部图像资源或文档内 SVG 元素片段。
         *
         * @param input `<feImage>` 引用的图像来源描述。
         * @param frame 滤镜基元在目标空间中的绘制矩形。
         * @param viewport 滤镜所在的 SVG 视口尺寸。
         * @param transform 从滤镜局部空间到输出空间的仿射变换。
         * @param owner 宿主滤镜所属元素（用于防止自引用环路）。
         * @param resources 外部资源回调集合。
         * @param chain 已访问引用链。
         * @return 图像资源引用或合成后的 SVG 片段图层；解析失败时返回 `nil`。
         * @throws 片段合成超限或任务取消时抛出错误。
         */
        private func filterArtwork(_ input: EBookSVGFilters.ImageReference, in frame: CGRect, viewport: CGSize,
                                   transform: CGAffineTransform, owner: EBookChapter.Element, resources: Resources,
                                   chain: Set<EBookReference>) throws -> EBookSVGFilters.ImageArtwork? {
            let path = input.origin.chapter.reference.path
            guard let reference = resources.imageReference(input.href, path) ?? EBookReference(href: input.href, from: path)
            else { return nil }
            let externalView = reference.fragment != nil && reference.path != path
                && reference.path != textLayout.chapter.reference.path && textLayout.svgResources?.isImageView(reference) == true
            if reference.fragment == nil || externalView {
                guard let size = resources.imageSize(reference), size.width > 0, size.height > 0 else { return nil }
                let attributes = input.aspectRatio.map { ["preserveAspectRatio": $0] } ?? [:]
                let fitted = resources.svgImageHasAspectRatio(reference) ? fitSVG(size, into: frame, attributes: attributes) : frame
                return .resource(reference, fitted)
            }
            guard let fragment = reference.fragment else { return nil }
            let scope: EBookSVGResources.Scope
            if reference.path == path {
                scope = input.origin
            } else if let document = try? textLayout.svgResources?.document(for: reference) {
                scope = document.scope
            } else { return nil }
            let local = reference.path == textLayout.chapter.reference.path
            guard chain.count < 32, !chain.contains(reference),
                  let target = scope.chapter.element(withFragment: fragment),
                  target.namespace == EBookMarkup.svgNamespace,
                  svgShapeNames.contains(target.name) || ["svg", "symbol", "g", "a", "image", "text", "use", "foreignobject"].contains(target.name),
                  !local || !owner.path.starts(with: target.path) else { return nil }
            var visited = chain
            if let id = owner.id { visited.insert(EBookReference(path: textLayout.chapter.reference.path, fragment: id)) }
            visited.insert(reference)
            let composer = local ? self : try resources.resourceComposer(scope)
            let inherited = EBookSVGMasks.inheritedPaint(for: target, in: scope, keys: svgInheritedStyles)
            let instance: UseInstance?
            if target.name == "symbol" || target.name == "svg" {
                let ancestors = (0..<target.path.count).compactMap { depth -> EBookTypography.SVGAncestor? in
                    guard let ancestor = scope.chapter.element(at: Array(target.path.prefix(depth))) else { return nil }
                    return (ancestor, scope.css.svgDeclarations(for: ancestor))
                }
                instance = UseInstance(root: target.path, ancestors: ancestors, frame: frame.applying(transform.inverted()),
                                       nonScalingStroke: false, paintScopes: [:], variables: [:])
            } else { instance = nil }
            let layers = try composer.svgNode(target, transform: transform, clip: frame, inherited: inherited, link: nil,
                                              viewport: viewport, resources: resources, resourceChain: visited, instance: instance)
            guard !layers.isEmpty else { return nil }
            #if EBOOK_HB_ONLY
            return .fragment(layers, nil)
            #else
            return .fragment(layers, composer.hb == nil ? composer.setter : nil)
            #endif
        }

        /**
         * @brief 解析元素的 `clip-path`（CSS 基本形状或 SVG `<clipPath>`）为页面空间下的矢量裁切路径。
         *
         * @param value `clip-path` 属性字符串。
         * @param bounds 元素对象边界矩形。
         * @param viewport 参考视口尺寸。
         * @param transform 局部空间到页面空间的仿射变换。
         * @param geometry 盒/SVG 参考框几何集合。
         * @param margin 可选的外边距框矩形（用于 `margin-box`）。
         * @param em 当前字体字号。
         * @param rightToLeft 是否为从右到左排版方向。
         * @param resources 外部资源回调集（提供跨文档裁剪文本排版器）。
         * @return 解析后的裁切路径；无效或无裁切时返回 `nil`。
         * @throws 裁剪文本几何提取失败或任务取消时抛出错误。
         */
        private func clipPath(for value: String, bounds: CGRect, viewport: CGSize, transform: CGAffineTransform,
                              geometry: EBookMaskImage.Geometry, margin: CGRect? = nil, em: CGFloat,
                              rightToLeft: Bool, resources: Resources) throws -> CGPath? {
            let coordinates = EBookClipCoordinates(pageViewport: resources.pageViewport, em: em, rightToLeft: rightToLeft)
            return try clips.path(for: value, bounds: bounds, viewport: viewport, transform: transform,
                                  geometry: geometry, margin: margin, coordinates: coordinates) { scope, text, instance, style, viewport in
                try resources.clipTextLayout(scope).clipGeometry(for: text, instance: instance, style: style, viewport: viewport)
            }
        }

        /**
         * @brief 解析元素的 CSS `mask-image` 或 SVG `mask` 属性，合成多图层离屏蒙版对象。
         *
         * @param style 元素样式声明字典。
         * @param bounds 元素对象边界矩形。
         * @param geometry 盒/SVG 参考框几何集合。
         * @param viewport 参考视口尺寸。
         * @param transform 局部空间到页面空间的仿射变换。
         * @param clip 当前裁切矩形。
         * @param em 当前字体字号，默认为 `16`。
         * @param resources 外部资源回调集合。
         * @param chain 已访问蒙版引用链（防递归蒙版环路）。
         * @return 构造好的 `EBookSVGMask`；未启用蒙版时返回 `nil`。
         * @throws 蒙版内容合成超限或任务取消时抛出错误。
         */
        private func svgMask(_ style: [String: String], bounds: CGRect, geometry: EBookMaskImage.Geometry,
                             viewport: CGSize, transform: CGAffineTransform, clip: CGRect, em: CGFloat = 16,
                             resources: Resources, chain: Set<EBookReference>) throws -> EBookSVGMask? {
            guard let plans = masks.plans(for: style, objectBounds: bounds, viewport: viewport,
                                          transform: transform, visited: chain) else { return nil }
            let sources = try plans.map { entry -> EBookSVGMask.MaskLayer in
                let plan: EBookSVGMasks.DefinitionPlan
                switch entry.plan {
                case .svg(let definition):
                    plan = definition
                case .image(let reference, let mode, let placement, let svgIntrinsic):
                    let intrinsic = svgIntrinsic ?? resources.imageSize(reference).flatMap { size in
                        guard size.width > 0, size.height > 0 else { return nil }
                        return EBookImageIntrinsicSize(width: size.width, height: size.height, ratio: size.width / size.height)
                    }
                    let content = intrinsic.flatMap {
                        placement.tiles(intrinsic: $0, geometry: geometry, transform: transform, visible: clip, em: em)
                    }.map { tiles in
                        EBookSVGMask.Content(region: tiles.region, mode: mode, linearLuminance: false,
                                                  artwork: .image(tiles, reference))
                    }
                    return .init(content: content, composite: entry.composite)
                case .gradient(let gradient, let mode, let placement, let color):
                    let content = placement.tiles(intrinsic: nil, geometry: geometry, transform: transform, visible: clip, em: em)
                        .map { tiles in
                            EBookSVGMask.Content(region: tiles.region, mode: mode, linearLuminance: false,
                                                      artwork: .gradient(tiles, gradient, color, em: em))
                        }
                    return .init(content: content, composite: entry.composite)
                case nil:
                    return .init(content: nil, composite: entry.composite)
                }
                let drawingClip = plan.region.boundingBoxOfPath.intersection(clip)
                guard !drawingClip.isEmpty else { return .init(content: nil, composite: entry.composite) }
                let composer = if plan.scope.chapter.reference.path == textLayout.chapter.reference.path {
                    self
                } else { try resources.resourceComposer(plan.scope) }
                var layers = try composer.svgNode(plan.element, transform: plan.transform, clip: drawingClip,
                    inherited: EBookSVGMasks.inheritedPaint(for: plan.element, in: plan.scope, keys: svgInheritedStyles),
                    link: nil, viewport: plan.viewport, resources: resources, resourceChain: chain.union([plan.reference]), isMaskSource: true)
                for index in layers.indices {
                    layers[index].objectGeometry = nil
                    layers[index].anchorPaths = []
                }
                let content = EBookSVGMask.Content(region: plan.region, mode: plan.mode, linearLuminance: plan.linearLuminance,
                                                        artwork: .svg(layers))
                return .init(content: content, composite: entry.composite)
            }
            return EBookSVGMask(sources: sources)
        }
    }

    /**
     * @brief SVG 文本排版引擎，负责 `<text>`、`<tspan>`、`<textPath>`、`inline-size` 自动换行、
     * `shape-inside`/旧式 `<flowRoot>` 区域流排版、字素簇定位、`textLength` 调整以及矢量填充描边。
     */
    private final class SVGTextLayout {
        /// Only shaping is backend-specific. Both feed the same SVG positioning and warp code.
        private enum SVGShaper {
            #if !EBOOK_HB_ONLY
            case coreText(CTTypesetter)
            #endif
            case hb(EBookHBText, NSAttributedString)

            func native(_ range: Range<Int>) -> NativeLine? {
                #if !EBOOK_HB_ONLY
                guard case let .coreText(setter) = self, !range.isEmpty else { return nil }
                return CTTypesetterCreateLine(setter, CFRange(location: range.lowerBound, length: range.count))
                #else
                return nil
                #endif
            }

            func clusters(_ line: NativeLine?, in range: Range<Int>, string: NSString,
                          measureAdvance: Bool, vertical: Bool, justifiedTo width: CGFloat? = nil) throws
                -> [PositionedText.Cluster] {
                if case let .hb(body, text) = self {
                    return try body.svgClusters(range, text: text, vertical: vertical, justifiedTo: width)
                }
                #if !EBOOK_HB_ONLY
                guard let line else { return [] }
                return try SVGTextLayout.shapedClusters(on: line, in: range, string: string,
                                                        measureAdvance: measureAdvance, vertical: vertical)
                #else
                return []
                #endif
            }

            func replacingText(_ text: NSAttributedString) throws -> SVGShaper {
                switch self {
                #if !EBOOK_HB_ONLY
                case .coreText: return .coreText(CTTypesetterCreateWithAttributedString(text))
                #endif
                case .hb(let body, _):
                    return .hb(try EBookHBText(text, embedded: [], mode: .horizontal, resources: body.fonts), text)
                }
            }
        }

        /// @brief 将文本的颜料属性值解析为矢量颜料源的回调类型。
        typealias PaintResolver = (String, String?, CGRect, CGRect, CGFloat) throws -> Vector.Paint.Source?
        /// @brief 所属电子书章节。
        let chapter: EBookChapter
        /// @brief 所属级联样式表。
        let css: EBookCSS
        /// @brief 父元素路径到直接子元素列表的映射。
        let children: [[Int]: [EBookChapter.Element]]
        /// @brief 章节常规正文的布局属性字符串。
        let hb: EBookHBText?
        let text: NSAttributedString
        /// @brief 章节正文源字符串（`NSString` 视图）。
        let source: NSString
        /// @brief SVG 定义区（`<defs>`、`<clipPath>` 等）文本的属性字符串。
        let definitionText: NSAttributedString
        /// @brief SVG 定义区文本的 `NSString` 视图。
        let definitionSource: NSString
        /// @brief 章节正文对应的 `CTFramesetter`。
        #if !EBOOK_HB_ONLY
        private(set) lazy var setter = CTFramesetterCreateWithAttributedString(text)
        #endif
        /// @brief SVG 定义区文本对应的 `CTTypesetter`；无定义区文本时为 `nil`。
        #if !EBOOK_HB_ONLY
        let definitionTypesetter: CTTypesetter?
        #endif
        /// @brief 按需实例化 `<use>`、`<clipPath>` 或省略号样式文本的闭包。
        let svgTextInstance: EBookTypography.SVGTextInstance
        /// @brief 将源文本 UTF-16 范围映射到最终布局文本范围的闭包。
        let layoutRange: (Range<Int>) -> Range<Int>
        /// @brief 可选的外部 SVG 文档资源表（供 `<textPath>` 与 `shape-inside` 跨文档引用使用）。
        let svgResources: EBookSVGResources?
        /// @brief 用于位图字体裁剪轮廓提取的缓存器。
        private let bitmapClips = BitmapGlyphClips()

        /**
         * @brief 初始化 SVG 文本排版引擎。
         *
         * @param chapter 电子书章节。
         * @param css 级联样式表。
         * @param children 子元素索引映射。
         * @param text 章节正文属性字符串。
         * @param definitionText SVG 定义子树属性字符串。
         * @param svgTextInstance 文本实例化回调。
         * @param layoutRange 源范围到布局范围的映射闭包。
         * @param svgResources 可选的外部 SVG 资源表。
         */
        init(chapter: EBookChapter, css: EBookCSS, children: [[Int]: [EBookChapter.Element]],
             text: NSAttributedString, hb: EBookHBText? = nil, definitionText: NSAttributedString,
             svgTextInstance: @escaping EBookTypography.SVGTextInstance,
             layoutRange: @escaping (Range<Int>) -> Range<Int>, svgResources: EBookSVGResources?) {
            self.chapter = chapter
            self.css = css
            self.children = children
            self.hb = hb
            self.text = text
            source = chapter.text.string as NSString
            self.definitionText = definitionText
            definitionSource = definitionText.string as NSString
            #if !EBOOK_HB_ONLY
            definitionTypesetter = hb == nil && definitionText.length > 0 ? CTTypesetterCreateWithAttributedString(definitionText) : nil
            #endif
            self.svgTextInstance = svgTextInstance
            self.layoutRange = layoutRange
            self.svgResources = svgResources
        }

        /**
         * @brief 提取 SVG 文本根元素作为 `<clipPath>` 子节点使用时的字形轮廓、单元格路径与可选对象变换框。
         *
         * @param element SVG 文本根元素。
         * @param instance 若通过 `<clipPath>` 或 `<use>` 实例化，传入对应的文本实例上下文。
         * @param style 文本根元素的合并 SVG 样式。
         * @param viewport 参考视口尺寸。
         * @return 合并后的字形轮廓路径、排印单元格路径及可选的 `transform-box` 参考矩形。
         * @throws 排版或字形追踪出错、任务取消时抛出错误。
         */
        func clipGeometry(for element: EBookChapter.Element, instance: EBookTypography.SVGInstance?, style: [String: String],
                          viewport: CGSize) throws -> (outline: CGPath, cells: CGPath, referenceBox: CGRect?) {
            let outline = CGMutablePath()
            let cells = CGMutablePath()
            let variables: EBookCSS.Variables = switch instance {
            case .clip(let host): css.computedVariables(for: host)
            case .use(_, _, let variables): variables
            case nil: [:]
            }
            let layers = try self.layers(for: element, style: style, transform: .identity, clip: .infinite, link: nil,
                                         viewport: viewport, opacity: 1, asClip: true, instance: instance,
                                         instanceRoot: instance == nil ? nil : element.path, instanceVariables: variables)
            for layer in layers where layer.svgVisible {
                let text: PositionedText
                switch layer.content {
                case .positionedText(let value), .graphicText(let value, _): text = value
                default: continue
                }
                let (path, transform) = text.cellOutline
                if let clip = layer.pathClip {
                    let glyphs = CGMutablePath()
                    try text.appendOutline(to: glyphs, bitmapClips: bitmapClips)
                    outline.addPath(glyphs.intersection(clip))
                    cells.addPath(EBookSVGClips.map(path, through: transform).intersection(clip))
                } else {
                    try text.appendOutline(to: outline, bitmapClips: bitmapClips)
                    cells.addPath(path, transform: transform)
                }
            }
            let referenceBox = try svgObjectTransformBox(style).map { box in
                try bounds(of: layers, in: viewport, includingStroke: box == .stroke)
            }
            return (outline, cells, referenceBox)
        }

        /**
         * @brief 计算一组 SVG 定位文本图层的局部对象边界框（可选包含描边轮廓）。
         *
         * @param layers 待测量的定位文本图层列表。
         * @param viewport 参考 SVG 视口尺寸。
         * @param includingStroke 是否合并字形描边外扩边界。
         * @return 合并后的对象外包矩形。
         * @throws 提取描边几何失败或任务取消时抛出错误。
         */
        func bounds(of layers: [Layer], in viewport: CGSize, includingStroke: Bool) throws -> CGRect {
            let geometry = SVGObjectGeometry(includesStroke: includingStroke)
            try appendGeometry(of: layers, in: viewport, transform: .identity, to: geometry)
            return geometry.bounds(includingStroke: includingStroke)
        }

        /**
         * @brief 将一组定位文本图层的单元格填充几何与可选描边轮廓追加到 `SVGObjectGeometry` 收集器中。
         *
         * @param layers 待收集的定位文本图层列表。
         * @param viewport 参考 SVG 视口尺寸。
         * @param transform 从文本局部空间到目标空间的仿射变换。
         * @param geometry 目标几何收集器。
         * @throws 提取字形轮廓或任务取消时抛出错误。
         */
        func appendGeometry(of layers: [Layer], in viewport: CGSize, transform: CGAffineTransform,
                            to geometry: SVGObjectGeometry) throws {
            let paint = EBookTypography.svgPaint.rawValue
            for layer in layers {
                try Task.checkCancellation()
                guard case .positionedText(let text) = layer.content else { continue }
                let (cell, map) = text.cellOutline
                geometry.fill.addPath(cell, transform: map.concatenating(transform))
                guard geometry.includesStroke else { continue }
                try text.glyphOutlines(where: { ($0[paint] as? [String: String])?["stroke"] != nil }) { path, attributes in
                    guard let style = attributes[paint] as? [String: String],
                          let value = attributes[NSAttributedString.Key.ebookHBFont.rawValue] ?? attributes[TextAttribute.font] else { return }
                    let em = EBookFont(value).size
                    if let outline = strokeOutline(text.warp?.outline(path) ?? path, style: style, transform: transform,
                        viewport: viewport, em: em, includesDashPattern: false) {
                        geometry.stroke.addPath(outline.path, transform: outline.inHostSpace ? .identity : transform)
                    }
                }
            }
        }

        /**
         * @brief 将单个 SVG 文本根元素（`<text>` 或 `<flowRoot>`）及其所有后代排版为定位文本图层序列。
         *
         * 自动在快速整段路径（简单水平单行文本）与完整字素簇路径（竖排、多行、逐字符坐标、旋转、
         * `textLength`、`<textPath>`、`inline-size` 换行、`shape-inside`、局部不透明度/交互样式等）之间切换。
         *
         * @param element SVG 文本根元素。
         * @param style 根元素的合并 SVG 样式。
         * @param transform 从文本元素局部空间到页面空间的仿射变换。
         * @param clip 页面空间矩形裁切区。
         * @param link 继承的超链接目标。
         * @param viewport 当前 SVG 视口尺寸。
         * @param viewBox 可选的当前 `viewBox` 矩形。
         * @param opacity 根元素继承的不透明度。
         * @param asClip 是否为裁剪路径模式（忽略颜料解析，保留位图字形追踪）。
         * @param instance 可选的 `<use>`/`<clipPath>` 文本实例化上下文。
         * @param instanceRoot `<use>` 影子子树根路径。
         * @param instanceVariables `<use>` 传入的 CSS 自定义变量。
         * @param resolvePaint 可选的矢量颜料解析回调。
         * @return 生成的文本图层列表。
         * @throws 排版、颜料解析或任务取消时抛出错误。
         */
        func layers(for element: EBookChapter.Element, style: [String: String], transform: CGAffineTransform,
                    clip: CGRect, link: EBookChapter.Link?, viewport: CGSize, viewBox: CGRect? = nil,
                    opacity: CGFloat, asClip: Bool = false,
                    instance: EBookTypography.SVGInstance? = nil, instanceRoot: [Int]? = nil,
                    instanceVariables: EBookCSS.Variables = [:], resolvePaint: PaintResolver? = nil) throws -> [Layer] {
            let determinant = transform.a * transform.d - transform.b * transform.c
            let inDefinition = element.svgDefinitionRange != nil
            let sourceRange = element.svgDefinitionRange ?? element.range
            guard !sourceRange.isEmpty, determinant.isFinite, determinant != 0 else { return [] }
            let cloned = try instance.flatMap { try svgTextInstance($0, element, .original) }
            if instance != nil, cloned == nil { return [] }
            let text = cloned ?? (inDefinition ? definitionText : self.text)
            let source = inDefinition ? definitionSource : self.source
            let layoutRange: (Range<Int>) -> Range<Int>
            if cloned != nil {
                layoutRange = { ($0.lowerBound - sourceRange.lowerBound)..<($0.upperBound - sourceRange.lowerBound) }
            } else {
                layoutRange = inDefinition ? { $0 } : self.layoutRange
            }
            let sourceText = inDefinition ? chapter.svgDefinitionText : chapter.text
            func authoredRange(_ range: Range<Int>, for node: EBookChapter.Element) -> Range<Int> {
                func ownsSpace(at offset: Int) -> Bool {
                    sourceText.sourcePoint(at: offset, affinity: .after)?.path.starts(with: node.path) == true
                }
                var start = range.lowerBound
                var end = range.upperBound
                // A collapsed space can be emitted while reading the next tspan. Its SVG position
                // still belongs to the first source text chunk that supplied the space.
                if sourceText.collapsedSpaces.contains(start), !ownsSpace(at: start) { start += 1 }
                if sourceText.collapsedSpaces.contains(end), ownsSpace(at: end) { end += 1 }
                return (start..<max(start, end)).clamped(to: sourceRange)
            }
            var positions: [(offset: Int, style: [String: String])] = [(sourceRange.lowerBound, style)]
            var nodes = [(element, sourceRange, style)]
            var opacitySpans: [(range: Range<Int>, opacity: CGFloat)] = []
            func collect(_ parent: EBookChapter.Element, style: [String: String], opacity: CGFloat) throws {
                try Task.checkCancellation()
                for child in children[parent.path, default: []] {
                    let extracted = inDefinition ? child.svgDefinitionRange ?? 0..<0 : child.range
                    let range = authoredRange(extracted, for: child)
                    guard !range.isEmpty || EBookMarkup.svgFlowBlocks.contains(child.name) else { continue }
                    let inherited = style.filter { svgInheritedStyles.contains($0.key) }
                    let declarations = css.svgDeclarations(for: child, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
                    let values = svgProperties(child, css: declarations, inherited: inherited)
                    nodes.append((child, range, values))
                    let childOpacity = svgOpacity(values["opacity"], inheriting: opacity) ?? 1
                    if !asClip, childOpacity < 1 { opacitySpans.append((layoutRange(range), childOpacity)) }
                    if svgCoordinates.contains(where: { values[$0] != nil }) {
                        let start = range.lowerBound
                        if positions.last?.offset == start {
                            positions[positions.count - 1].style.merge(values) { _, new in new }
                        } else {
                            positions.append((start, values))
                        }
                    }
                    try collect(child, style: values, opacity: childOpacity)
                }
            }
            try collect(element, style: style, opacity: opacity)
            let paint = asClip || !nodes.contains {
                isSVGPaintReference($0.2["fill"]) || $0.2["stroke"].map { $0 != "none" } == true
            } ? nil : resolvePaint
            let styledRange = layoutRange(sourceRange)
            let mode = EBookTypography.svgWritingMode(in: text, at: styledRange.lowerBound)
            let multiline = source.range(of: "\n", options: [], range: NSRange(sourceRange)).location != NSNotFound
            let box = viewBox ?? CGRect(origin: .zero, size: viewport)
            var wrapping: InlineWrap?
            var shape: ShapeFlow?
            if styledRange.lowerBound < text.length,
               !nodes.contains(where: { $0.0.name == "textpath" }) {
                let font = EBookFont.read(text, at: styledRange.lowerBound)
                let em = font?.size ?? 16
                if element.name == "flowroot" {
                    let areas = try legacyFlowAreas(for: element, style: style, view: box, em: em,
                                                    instanceRoot: instanceRoot, instanceVariables: instanceVariables)
                    shape = ShapeFlow(areas: areas, alignment: FlowAlignment(style, mode: mode))
                } else {
                    shape = try shapeFlow(style, view: box, em: em, mode: mode)
                }
                if shape == nil, let value = style["inline-size"] {
                    wrapping = InlineWrap(value, style: style, mode: mode, viewport: box.size, em: em)
                }
            }
            let typesetter: SVGShaper
            if let hb {
                let body = cloned == nil && !inDefinition ? hb
                    : try EBookHBText(text, embedded: [], mode: mode, resources: hb.fonts)
                typesetter = .hb(body, text)
            } else if let cloned {
                #if !EBOOK_HB_ONLY
                typesetter = .coreText(CTTypesetterCreateWithAttributedString(cloned))
                #else
                return []
                #endif
            } else {
                #if !EBOOK_HB_ONLY
                guard let original = inDefinition ? definitionTypesetter : CTFramesetterGetTypesetter(setter) else { return [] }
                typesetter = .coreText(original)
                #else
                return []
                #endif
            }
            var shiftedBaseline = false
            var hasInteractionStyles = false
            if styledRange.upperBound <= text.length {
                text.enumerateAttributes(in: NSRange(styledRange)) { attributes, _, stop in
                    shiftedBaseline = shiftedBaseline || (attributes[EBookTypography.svgBaselineOffset] as? CGFloat ?? 0) != 0
                    hasInteractionStyles = hasInteractionStyles || attributes[EBookTypography.svgPointerDisabled] as? Bool == true
                        || attributes[EBookTypography.svgHidden] as? Bool == true
                    if shiftedBaseline && hasInteractionStyles { stop.pointee = true }
                }
            }
            if hb != nil || wrapping != nil || shape != nil || mode != .horizontal || multiline || shiftedBaseline || hasInteractionStyles
                || !opacitySpans.isEmpty || nodes.contains(where: { node, _, values in
                node.name == "textpath" || values["rotate"] != nil || textLength(values) != nil
                    || svgCoordinates.contains { textList(values[$0]).count > 1 }
            }) {
                let ellipsis = wrapping?.ellipsizes == true ? try svgTextInstance(instance, element, .ellipsis) : nil
                let (positioned, chunks, inlineClip, markers) = try svgPositionedClusters(in: sourceRange, nodes: nodes, typesetter: typesetter,
                                                                   source: source, text: text, layoutRange: layoutRange,
                                                                   transform: transform, clip: clip, link: link,
                                                                   viewBox: box, mode: mode, wrapping: wrapping, shape: shape, ellipsis: ellipsis,
                                                                   bitmapClips: asClip ? bitmapClips : nil)
                var layers = positioned
                var opacityRanges: [(Range<Int>, CGFloat)] = []
                if !opacitySpans.isEmpty {
                    let offsets = layers.map { layer in
                        if case .positionedText(let text) = layer.content { return text.cluster?.range.lowerBound ?? Int.max }
                        return Int.max
                    }
                    func layerIndex(at offset: Int) -> Int {
                        var lower = 0
                        var upper = offsets.count
                        while lower < upper {
                            let middle = (lower + upper) / 2
                            if offsets[middle] < offset { lower = middle + 1 }
                            else { upper = middle }
                        }
                        return lower
                    }
                    opacityRanges = opacitySpans.reversed().map {
                        (layerIndex(at: $0.range.lowerBound)..<layerIndex(at: $0.range.upperBound), $0.opacity)
                    }
                }
                let firstMarker = layers.count
                layers += markers.map { marker in
                    var layer = Layer(content: .positionedText(marker.text), clip: clip, link: link)
                    if instance == nil, !inDefinition, !asClip { layer.elidedText = marker.hidden }
                    return layer
                }
                setTextInteraction(in: &layers)
                if let paint {
                    let boundaries = Set(opacityRanges.flatMap { [$0.0.lowerBound, $0.0.upperBound] })
                    let paintChunks = firstMarker == layers.count ? chunks : chunks + [firstMarker..<layers.count]
                    try addPaints(to: &layers, chunks: paintChunks, viewport: viewport, transform: transform,
                                  splitAt: boundaries, resolve: paint)
                }
                for (range, opacity) in opacityRanges { Layer.composite(opacity, layers: &layers, in: range) }
                for index in firstMarker..<layers.count {
                    guard case .positionedText(let marker) = layers[index].content else { continue }
                    let (cell, map) = marker.cellOutline
                    layers[index].content = .graphicText(marker, cell: EBookSVGClips.map(cell, through: map))
                }
                if let inlineClip { Layer.clip(&layers, to: inlineClip) }
                return layers
            }

            #if !EBOOK_HB_ONLY
            guard case let .coreText(typesetter) = typesetter else { return [] }
            var layers: [Layer] = []
            var chunk: [PositionedText] = []
            var chunks: [Range<Int>] = []
            var cursor = CGPoint.zero
            var initialX: CGFloat = 0
            var anchor: CGFloat = 0
            var rightToLeft = false
            func finishChunk() {
                let start = layers.count
                let offset = (cursor.x - initialX) * anchor
                for var text in chunk {
                    text.baseline.x -= offset
                    layers.append(Layer(content: .positionedText(text), clip: clip, link: link))
                }
                if paint != nil, start < layers.count { chunks.append(start..<layers.count) }
                chunk.removeAll(keepingCapacity: true)
            }
            for (index, position) in positions.enumerated() {
                try Task.checkCancellation()
                let limit = index + 1 < positions.count ? positions[index + 1].offset : sourceRange.upperBound
                let range = layoutRange(position.offset..<limit)
                guard !range.isEmpty, range.upperBound <= text.length else { continue }
                let value = EBookFont.read(text, at: range.lowerBound)
                let em = value?.size ?? 16
                let attributes = position.style
                let x = length(attributes["x"], relative: viewport.width, em: em)
                let y = length(attributes["y"], relative: viewport.height, em: em)
                let dx = length(attributes["dx"], relative: viewport.width, em: em) ?? 0
                let dy = length(attributes["dy"], relative: viewport.height, em: em) ?? 0
                if index == 0 || x != nil || y != nil {
                    finishChunk()
                    cursor = CGPoint(x: (x ?? cursor.x) + dx, y: (y ?? cursor.y) + dy)
                    initialX = cursor.x
                    anchor = switch attributes["text-anchor"] {
                    case "middle": 0.5
                    case "end": 1
                    default: 0
                    }
                    rightToLeft = attributes["direction"] == "rtl"
                } else {
                    cursor.x += dx
                    cursor.y += dy
                }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: range.lowerBound, length: range.count))
                let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                guard advance.isFinite else { continue }
                let baseline = CGPoint(x: rightToLeft ? cursor.x - advance : cursor.x, y: cursor.y)
                chunk.append(PositionedText(line: line, baseline: baseline, transform: transform))
                cursor.x += rightToLeft ? -advance : advance
            }
            finishChunk()
            setTextInteraction(in: &layers)
            if let paint {
                try addPaints(to: &layers, chunks: chunks, viewport: viewport, transform: transform, resolve: paint)
            }
            return layers
            #else
            return []
            #endif
        }

        /**
         * @brief 根据 Core Text 运行段上附带的 SVG 可见性与指针禁用自定义属性，为每个文本图层设置 `svgVisible` 与 `pointerRegion`。
         *
         * @param layers 待更新交互状态的定位文本图层数组。
         */
        private func setTextInteraction(in layers: inout [Layer]) {
            for index in layers.indices {
                guard case .positionedText(let text) = layers[index].content else { continue }
                #if !EBOOK_HB_ONLY
                let run = text.cluster?.runs.first?.run ?? text.line.flatMap { (CTLineGetGlyphRuns($0) as? [CTRun])?.first }
                let attributes = text.hb?.attributes ?? run.map { CTRunGetAttributes($0) as NSDictionary }
                #else
                let attributes = text.hb?.attributes
                #endif
                layers[index].svgVisible = attributes?[EBookTypography.svgHidden.rawValue] as? Bool != true
                if attributes?[EBookTypography.svgPointerDisabled.rawValue] as? Bool == true {
                    layers[index].pointerRegion = .excluded
                } else if text.warp != nil {
                    layers[index].pointerRegion = .paths(fill: text.cellOutline.0, rule: .winding)
                } else {
                    layers[index].pointerRegion = .content
                }
            }
        }

        /**
         * @brief 计算整段 SVG 文本元素的统一对象边界框，并为各文本块批量附加矢量填充（渐变/图案）与描边。
         *
         * @param layers 定位文本图层数组。
         * @param chunks 需要分别合并字形轮廓的图层索引区间列表。
         * @param viewport 当前 SVG 视口尺寸。
         * @param transform 文本局部空间到页面空间的仿射变换。
         * @param boundaries 不透明度分组边界索引集合，防止颜料合并跨越不同不透明度合成组。
         * @param resolve 颜料解析回调。
         * @throws 轮廓提取、颜料解析或任务取消时抛出错误。
         */
        private func addPaints(to layers: inout [Layer], chunks: [Range<Int>], viewport: CGSize,
                               transform: CGAffineTransform, splitAt boundaries: Set<Int> = [], resolve: PaintResolver) throws {
            let inverse = transform.inverted()
            // Paint servers on a tspan or textPath use the entire text element's glyph cells.
            let objectBounds = layers.reduce(CGRect.null) { bounds, layer in
                guard case .positionedText(let text) = layer.content else { return bounds }
                let (cell, map) = text.cellOutline
                return bounds.union(EBookSVGClips.map(cell, through: map.concatenating(inverse)).boundingBoxOfPath)
            }
            for chunk in chunks {
                try addPaints(to: &layers, in: chunk, viewport: viewport, transform: transform, inverse: inverse,
                              objectBounds: objectBounds, splitAt: boundaries, resolve: resolve)
            }
        }

        /**
         * @brief 对单个文本块区间内的连续同样式字形进行轮廓分组，按 `paint-order` 挂接字形填充及前后描边。
         *
         * @param layers 定位文本图层数组。
         * @param range 当前处理的文本块索引区间。
         * @param viewport 当前 SVG 视口尺寸。
         * @param transform 局部到页面空间的仿射变换。
         * @param inverse `transform` 的逆矩阵。
         * @param objectBounds 整个文本元素的对象边界框。
         * @param boundaries 强制切分颜料分组的图层边界索引集合。
         * @param resolve 颜料解析回调。
         * @throws 轮廓提取、颜料解析或任务取消时抛出错误。
         */
        private func addPaints(to layers: inout [Layer], in range: Range<Int>, viewport: CGSize,
                               transform: CGAffineTransform, inverse: CGAffineTransform, objectBounds: CGRect,
                               splitAt boundaries: Set<Int>, resolve: PaintResolver) throws {
            struct GlyphGroup {
                let style: [String: String]
                let em: CGFloat
                let outline = CGMutablePath()
                let first: Int
                var last: Int
            }
            let attribute = EBookTypography.svgPaint.rawValue
            var groups: [GlyphGroup] = []
            var beginsGroup = true
            for index in range {
                if boundaries.contains(index) { beginsGroup = true }
                guard case .positionedText(let text) = layers[index].content else { continue }
                if !layers[index].svgVisible {
                    beginsGroup = true
                    continue
                }
                try text.glyphOutlines(where: { attributes in
                    if let style = attributes[attribute] as? [String: String], !style.isEmpty { return true }
                    beginsGroup = true
                    return false
                }) { path, attributes in
                    guard let style = attributes[attribute] as? [String: String] else { return }
                    let em = style["stroke"] != nil && style.values.contains { $0.contains("em") }
                        ? EBookFont(attributes[NSAttributedString.Key.ebookHBFont.rawValue] ?? attributes[TextAttribute.font]!).size : 16
                    if beginsGroup || groups.last?.style != style || groups.last?.em != em {
                        groups.append(GlyphGroup(style: style, em: em, first: index, last: index))
                        beginsGroup = false
                    }
                    let groupIndex = groups.count - 1
                    groups[groupIndex].outline.addPath(text.warp?.outline(path) ?? path, transform: inverse)
                    groups[groupIndex].last = index
                }
            }
            for group in groups where !group.outline.isEmpty {
                if let fill = group.style["fill"], let opacity = svgOpacity(group.style["fill-opacity"], inheriting: 1), opacity > 0,
                   let source = try resolve(fill, group.style["color"], objectBounds, group.outline.boundingBoxOfPath, opacity),
                   case .positionedText(var text) = layers[group.first].content {
                    let path = EBookSVGClips.map(group.outline, through: transform)
                    text.glyphFills.append(Vector.Paint(path: path, source: source))
                    layers[group.first].content = .positionedText(text)
                }
                guard let stroke = group.style["stroke"],
                      let opacity = svgOpacity(group.style["stroke-opacity"], inheriting: 1), opacity > 0,
                      let outline = strokeOutline(group.outline, style: group.style, transform: transform,
                                                  viewport: viewport, em: group.em) else { continue }
                let ink = outline.inHostSpace
                    ? EBookSVGClips.map(outline.path, through: inverse).boundingBoxOfPath : outline.path.boundingBoxOfPath
                guard let source = try resolve(stroke, group.style["color"], objectBounds, ink, opacity) else { continue }
                let path = outline.inHostSpace ? outline.path : EBookSVGClips.map(outline.path, through: transform)
                let paint = Vector.Paint(path: path, source: source)
                let order = group.style["paint-order"].flatMap(Vector.PaintOperation.order) ?? Vector.PaintOperation.allCases
                let below = order.first(where: { $0 != .markers }) == .stroke
                let index = below ? group.first : group.last
                guard case .positionedText(var text) = layers[index].content else { continue }
                if below { text.strokesBelow.append(paint) }
                else { text.strokesAbove.append(paint) }
                layers[index].content = .positionedText(text)
            }
        }

        /**
         * @brief 单个可定位字符（Unicode 标量）携带的作者声明绝对坐标、相对偏移、旋转角、锚点及所属路径信息。
         */
        private struct TextPosition {
            /// @brief 标量在章节源文本中的 UTF-16 范围。
            let source: Range<Int>
            /// @brief 映射后在布局属性字符串中的起始 UTF-16 偏移。
            let layoutOffset: Int
            /// @brief 沿内联轴显式指定的绝对坐标（横排为 `x`，竖排为 `y`）。
            var x: CGFloat?
            /// @brief 沿交叉轴显式指定的绝对坐标（横排为 `y`，竖排为 `-x`）。
            var y: CGFloat?
            /// @brief 内联/交叉轴相对位移（对应 `dx`/`dy`）。
            var delta = CGPoint.zero
            /// @brief 字形独立旋转角（弧度，对应 `rotate`）。
            var angle: CGFloat = 0
            /// @brief `text-anchor` 对齐比例（0 为 start、0.5 为 middle、1 为 end）。
            var anchor: CGFloat = 0
            /// @brief 当前字符是否处于水平从右到左排版方向。
            var rightToLeft = false
            /// @brief 若字符位于 `<textPath>` 内，记录该 `<textPath>` 在 `nodes` 中的索引。
            var path: Int?
        }

        /**
         * @brief 经过 Core Text 塑形、行拆分与 `textLength` 调整后待落位的单个字素簇记录。
         */
        private struct TextCluster {
            /// @brief 底层塑形字素簇数据。
            let glyphs: PositionedText.Cluster
            /// @brief 该簇所属的 `CTLine`。
            let line: NativeLine?
            /// @brief 所在排版行索引。
            let lineIndex: Int
            /// @brief 当前行相对于文本块首行的块向累积偏移。
            let blockOffset: CGFloat
            /// @brief 关联的首字符作者定位信息。
            let position: TextPosition
            /// @brief 从同一簇内后续组合记号或连字尾字符顺延过来的相对偏移量。
            let carry: CGPoint
            /// @brief 截至当前簇累计的 `dx` 相对内联位移。
            let relativeX: CGFloat
            /// @brief 由 `dominant-baseline`/`baseline-shift` 产生的基线偏移量。
            let baselineOffset: CGFloat
            /// @brief 是否参与行尾对齐与省略宽度统计（行末悬挂空白为 `false`）。
            let alignsLine: Bool
            /// @brief 由竖排步进校正与 `textLength` 调整引入的附加内联位移。
            var shift: CGFloat = 0
            /// @brief 由竖排步进校正与 `spacingAndGlyphs` 引入的内联缩放比例。
            var scale: CGFloat = 1

            /// @brief 簇在行内的对齐支点横坐标（RTL 取右缘，LTR 取左缘）。
            var pivot: CGFloat { position.rightToLeft ? glyphs.bounds.maxX : glyphs.bounds.minX }
            /// @brief 计入相对位移与附加偏移后的簇支点横坐标。
            var x: CGFloat { pivot + relativeX + shift }
            /// @brief 应用当前位移与缩放后的排印单元格矩形。
            var cell: CGRect {
                let bounds = glyphs.bounds
                return CGRect(x: x + (bounds.minX - pivot) * scale, y: bounds.minY,
                              width: bounds.width * scale, height: bounds.height)
            }
        }

        /**
         * @brief SVG `textLength` 与 `lengthAdjust` 属性的解析约束记录。
         */
        private struct TextLength {
            /// @brief 受约束文本在布局字符串中的 UTF-16 范围。
            let range: Range<Int>
            /// @brief 目标内联总步进长度。
            let advance: CGFloat
            /// @brief 是否为 `spacingAndGlyphs` 模式（同步缩放字形宽度与间距）。
            let scaleGlyphs: Bool
            /// @brief 该范围是否采用水平从右到左方向。
            let rightToLeft: Bool
        }

        /**
         * @brief SVG 2 `inline-size` 自动换行与溢出省略配置。
         */
        private struct InlineWrap {
            /// @brief 每行可用的最大内联排版宽度。
            let width: CGFloat
            /// @brief 是否将超出内联宽度的文本裁切到包装条带内。
            let clips: Bool
            /// @brief 溢出时是否在行末绘制省略号标记（`text-overflow: ellipsis`）。
            let ellipsizes: Bool
            /// @brief 行内对齐锚点比例（0、0.5 或 1）。
            let anchor: CGFloat
            /// @brief 是否为水平从右到左排版方向。
            let rightToLeft: Bool

            /**
             * @brief 根据 `inline-size` 与文本容器样式构造自动换行配置。
             *
             * @param value `inline-size` 属性原始值。
             * @param style 文本根元素合并后的样式字典。
             * @param mode 当前书写模式。
             * @param viewport 参考视口尺寸。
             * @param em 当前字体字号。
             */
            init?(_ value: String, style: [String: String], mode: EBookWritingMode, viewport: CGSize, em: CGFloat) {
                let axis = mode == .horizontal ? viewport.width : viewport.height
                let size = length(value, relative: axis, em: em)
                    ?? EBookCSSMeasurement(value, nonnegative: true)?.resolve(relative: axis, em: em, viewport: viewport)
                guard let size, size.isFinite, size > 0, size <= 32_768 else { return nil }
                width = size
                ellipsizes = style["text-overflow"] == "ellipsis"
                clips = ellipsizes || ["hidden", "clip", "scroll", "auto"].contains(style["overflow"] ?? "")
                    || style["text-overflow"] == "clip"
                anchor = switch style["text-anchor"] {
                case "middle": 0.5
                case "end": 1
                default: 0
                }
                rightToLeft = mode == .horizontal && style["direction"] == "rtl"
            }
        }

        /**
         * @brief 自动换行或区域流排版生成的单行文本切片及其定位与两端对齐信息。
         */
        private struct LineRange {
            /// @brief 该行实际绘制的布局文本 UTF-16 范围（含悬挂尾空白）。
            let drawing: Range<Int>
            /// @brief 用于对齐与宽度测量的截止偏移（排除行尾悬挂空白）。
            let alignmentEnd: Int
            /// @brief 区域流排版为该行计算的基准起点坐标；非区域流时为 `nil`。
            var origin: CGPoint? = nil
            /// @brief 启用两端对齐（`justify`）时该行应拉伸到的目标宽度。
            var justificationWidth: CGFloat? = nil
            /// @brief 区域流中当前行生效的段落对齐配置。
            var alignment: FlowAlignment? = nil
        }

        /**
         * @brief 行末溢出时生成的省略号定位文本及其所遮蔽隐藏的源布局范围列表。
         */
        private struct OverflowMarker {
            /// @brief 省略号字形对应的定位文本。
            let text: PositionedText
            /// @brief 被该省略号替代隐藏的连续布局文本范围集合。
            let hidden: [Range<Int>]
        }

        /**
         * @brief SVG 2 `shape-inside` 或旧式 `<flowRoot>` 区域流排版的目标多边形区域集合与默认对齐方式。
         */
        private struct ShapeFlow {
            /// @brief 按顺序填充文本的可用矢量路径区域列表（已扣除排除区域）。
            let areas: [CGPath]
            /// @brief 容器默认的段落对齐与方向配置。
            let alignment: FlowAlignment
        }

        /**
         * @brief 区域流文本的水平对齐锚点、书写方向与两端对齐标志。
         */
        private struct FlowAlignment {
            /// @brief 行内起点锚点比例（0 为左/起始，0.5 为居中，1 为右/结束）。
            let anchor: CGFloat
            /// @brief 是否为水平从右到左排版方向。
            let rightToLeft: Bool
            /// @brief 是否启用两端对齐（`text-align: justify`）。
            let justifies: Bool

            /**
             * @brief 根据元素样式与书写模式解析区域流对齐方式。
             *
             * @param style 元素样式声明字典。
             * @param mode 当前书写模式。
             */
            init(_ style: [String: String], mode: EBookWritingMode) {
                let rtl = mode == .horizontal && style["direction"] == "rtl"
                let alignment = style["text-align"]
                rightToLeft = rtl
                justifies = alignment == "justify"
                anchor = switch alignment {
                case "center": 0.5
                case "left": 0
                case "right": 1
                case "end": rtl ? 0 : 1
                default: rtl ? 1 : 0
                }
            }
        }

        /**
         * @brief 区域流排版形状的展平轮廓表示，用于计算任意水平行带内完全落在形状内部的可用线段区间。
         */
        private struct FlowContour {
            /// @brief 原始区域路径（用于中点内外包含判定）。
            let path: CGPath
            /// @brief 展平后的轮廓边集合，每条边按 `top.y <= bottom.y` 排序。
            let edges: [(top: CGPoint, bottom: CGPoint)]

            /**
             * @brief 将指定矢量路径展平并收集其所有非退化闭合轮廓边。
             *
             * @param path 目标流区域路径。
             */
            init(_ path: CGPath) {
                self.path = path
                var edges: [(CGPoint, CGPoint)] = []
                var first: CGPoint?
                var current: CGPoint?
                func addEdge(to point: CGPoint) {
                    if let current, current != point {
                        edges.append(current.y <= point.y ? (current, point) : (point, current))
                    }
                    current = point
                }
                path.flattened(threshold: 0.01).applyWithBlock { raw in
                    let element = raw.pointee
                    switch element.type {
                    case .moveToPoint:
                        if let first { addEdge(to: first) }
                        first = element.points[0]
                        current = first
                    case .addLineToPoint: addEdge(to: element.points[0])
                    case .closeSubpath: if let first { addEdge(to: first) }
                    default: break
                    }
                }
                if let first { addEdge(to: first) }
                self.edges = edges
            }

            /**
             * @brief 计算给定水平行带矩形内完全位于轮廓内部的所有可用水平区间。
             *
             * @param band 候选文本行占据的水平带矩形。
             * @return 从左到右排列的可用水平 `x` 区间数组。
             */
            func spans(in band: CGRect) -> [Range<CGFloat>] {
                // Between projections of the contour edges, a vertical segment stays on the same
                // side of the boundary through the entire line band. Ignore ties at its top and bottom.
                let cuts: [Range<CGFloat>] = edges.compactMap { top, bottom in
                    guard top.y < band.maxY - 0.00001, bottom.y > band.minY + 0.00001 else { return nil }
                    if top.y == bottom.y { return min(top.x, bottom.x)..<max(top.x, bottom.x) }
                    let ratio = (bottom.x - top.x) / (bottom.y - top.y)
                    let x1 = top.x + (max(band.minY, top.y) - top.y) * ratio
                    let x2 = top.x + (min(band.maxY, bottom.y) - top.y) * ratio
                    return min(x1, x2)..<max(x1, x2)
                }.sorted { $0.lowerBound < $1.lowerBound }
                var start = band.minX
                var spans: [Range<CGFloat>] = []
                func append(to end: CGFloat) {
                    if end - start > 0.00001, path.contains(CGPoint(x: (start + end) / 2, y: band.midY)) {
                        spans.append(start..<end)
                    }
                }
                for cut in cuts {
                    append(to: min(cut.lowerBound, band.maxX))
                    start = max(start, cut.upperBound)
                }
                append(to: band.maxX)
                return spans
            }
        }

        /**
         * @brief 解析 SVG 2 `shape-inside`、`shape-subtract`、`shape-padding` 与 `shape-margin` 为区域流配置。
         *
         * @param style 文本根元素样式字典。
         * @param view 当前 SVG `viewBox` 矩形。
         * @param em 当前字体字号。
         * @param mode 当前书写模式。
         * @return 解析成功的 `ShapeFlow`；未声明或无有效区域时返回 `nil`。
         * @throws 任务取消时抛出错误。
         */
        private func shapeFlow(_ style: [String: String], view: CGRect, em: CGFloat,
                               mode: EBookWritingMode) throws -> ShapeFlow? {
            guard let inside = style["shape-inside"], inside.utf8.count <= 16_384 else { return nil }
            let rtl = mode == .horizontal && style["direction"] == "rtl"
            let coords = EBookClipCoordinates(pageViewport: chapter.fixedPageSize ?? view.size, em: em, rightToLeft: rtl)
            func shapes(_ value: String) -> [Substring] {
                EBookCSS.components(value[...], separatedBy: ",").flatMap { EBookCSS.words(in: $0) }
            }
            func outline(_ value: Substring) -> (CGPath, [String: String])? {
                if let url = EBookCSS.address(in: value), url.rest.isEmpty {
                    guard let reference = textPathSource(url.url, in: chapter, css: css, resources: svgResources),
                          let path = svgShape(reference.element, viewport: view.size, attributes: reference.properties),
                          let map = svgTransform(reference.element, style: reference.properties, view: view,
                                                 em: em, cssTransform: reference.authoredTransform, shape: path,
                                                 pageViewport: coords.pageViewport) else { return nil }
                    let rule: CGPathFillRule = reference.properties["fill-rule"] == "evenodd" ? .evenOdd : .winding
                    return (EBookSVGClips.map(path.normalized(using: rule), through: map), reference.properties)
                }
                guard let path = EBookSVGClips.basicShape(String(value), in: view, coordinates: coords) else { return nil }
                return (path, [:])
            }
            func inset(_ path: CGPath, by distance: CGFloat) -> CGPath {
                guard distance != 0, !path.isEmpty else { return path }
                let edge = path.copy(strokingWithWidth: abs(distance) * 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
                return distance > 0 ? path.subtracting(edge) : path.union(edge)
            }
            var areas: [CGPath] = []
            let padding = max(0, length(style["shape-padding"], em: em) ?? 0)
            for token in shapes(inside).prefix(64) {
                try Task.checkCancellation()
                if let (path, _) = outline(token) { areas.append(inset(path, by: padding)) }
            }
            guard !areas.isEmpty else { return nil }
            var exclusions: CGPath = CGMutablePath()
            if let subtract = style["shape-subtract"], subtract.utf8.count <= 16_384 {
                for token in shapes(subtract).prefix(64) {
                    try Task.checkCancellation()
                    if let (path, properties) = outline(token) {
                        let margin = max(0, length(properties["shape-margin"] ?? style["shape-margin"], em: em) ?? 0)
                        exclusions = exclusions.union(inset(path, by: -margin))
                    }
                }
            }
            if !exclusions.isEmpty { areas = areas.map { $0.subtracting(exclusions) } }
            return ShapeFlow(areas: areas, alignment: FlowAlignment(style, mode: mode))
        }

        /**
         * @brief 解析 SVG 1.2 Tiny/Inkscape `<flowRoot>` 中的 `<flowRegion>` 与 `<flowRegionExclude>` 子树为区域路径列表。
         *
         * @param element `<flowRoot>` 根元素。
         * @param style 根元素合并样式。
         * @param view 当前 SVG `viewBox` 矩形。
         * @param em 当前字体字号。
         * @param instanceRoot `<use>` 影子子树根路径。
         * @param instanceVariables `<use>` 传入的 CSS 自定义变量。
         * @return 扣除排除区域后的有序流区域路径列表。
         * @throws 任务取消时抛出错误。
         */
        private func legacyFlowAreas(for element: EBookChapter.Element, style: [String: String], view: CGRect,
                                     em: CGFloat, instanceRoot: [Int]?, instanceVariables: EBookCSS.Variables) throws -> [CGPath] {
            let ownScope = EBookSVGResources.Scope(chapter: chapter, css: css, children: children)
            let pageViewport = chapter.fixedPageSize ?? view.size
            typealias Element = EBookChapter.Element
            typealias Scope = EBookSVGResources.Scope
            typealias Instance = (root: [Int]?, variables: EBookCSS.Variables)
            let instance = (instanceRoot, instanceVariables)

            func properties(_ node: Element, in scope: Scope, inherited: [String: String], instance: Instance)
                -> (style: [String: String], cssTransform: Bool) {
                let declarations = scope.css.svgDeclarations(for: node, instanceRoot: instance.root, instanceVariables: instance.variables)
                return (svgProperties(node, css: declarations, inherited: inherited), declarations["transform"] != nil)
            }
            func outline(_ node: Element, in scope: Scope, inherited: [String: String], instance: Instance,
                         visited: Set<EBookReference>) throws -> CGPath? {
                try Task.checkCancellation()
                let (style, cssTransform) = properties(node, in: scope, inherited: inherited, instance: instance)
                let path = svgShape(node, viewport: view.size, attributes: style)
                guard let map = svgTransform(node, style: style, view: view, em: em, cssTransform: cssTransform,
                                             shape: path, pageViewport: pageViewport) else { return nil }
                if let path {
                    let rule: CGPathFillRule = style["fill-rule"] == "evenodd" ? .evenOdd : .winding
                    return EBookSVGClips.map(path.normalized(using: rule), through: map)
                }
                let childStyle = style.filter { svgInheritedStyles.contains($0.key) }
                if node.name == "use" {
                    guard visited.count < 32,
                          let target = useTarget(style["href"], from: node, in: scope.chapter, resources: svgResources),
                          !visited.contains(target.reference) else { return nil }
                    let targetScope = target.scope ?? scope
                    let variables = scope.css.computedVariables(for: node, instanceRoot: instance.root, instanceVariables: instance.variables)
                    let translation = CGAffineTransform(translationX: svgGeometryLength(style["x"], relative: view.width, em: em) ?? 0,
                                                        y: svgGeometryLength(style["y"], relative: view.height, em: em) ?? 0)
                    let region = try outline(target.element, in: targetScope, inherited: childStyle,
                                             instance: (target.element.path, variables), visited: visited.union([target.reference]))
                    return region.map { EBookSVGClips.map($0, through: translation.concatenating(map)) }
                }
                guard node.name == "g" || node.name == "flowregionexclude" else { return nil }
                var union: CGPath = CGMutablePath()
                for child in scope.children[node.path, default: []] {
                    if let shape = try outline(child, in: scope, inherited: childStyle, instance: instance, visited: visited) {
                        union = union.union(shape)
                    }
                }
                return EBookSVGClips.map(union, through: map)
            }

            let nodes = children[element.path, default: []]
            let inherited = style.filter { svgInheritedStyles.contains($0.key) }
            var commonExclusion: CGPath = CGMutablePath()
            for node in nodes where node.name == "flowregionexclude" {
                if let shape = try outline(node, in: ownScope, inherited: inherited, instance: instance, visited: []) {
                    commonExclusion = commonExclusion.union(shape)
                }
            }
            var areas: [CGPath] = []
            for region in nodes where region.name == "flowregion" {
                try Task.checkCancellation()
                let (regionStyle, cssTransform) = properties(region, in: ownScope, inherited: inherited, instance: instance)
                guard let map = svgTransform(region, style: regionStyle, view: view, em: em,
                                             cssTransform: cssTransform, pageViewport: pageViewport) else { continue }
                let childStyle = regionStyle.filter { svgInheritedStyles.contains($0.key) }
                var include: [CGPath] = []
                var exclude = commonExclusion
                for node in children[region.path, default: []] {
                    guard let shape = try outline(node, in: ownScope, inherited: childStyle,
                                                  instance: instance, visited: []), !shape.isEmpty else { continue }
                    let path = EBookSVGClips.map(shape, through: map)
                    if node.name == "flowregionexclude" { exclude = exclude.union(path) }
                    else { include.append(path) }
                }
                areas += exclude.isEmpty ? include : include.map { $0.subtracting(exclude) }
            }
            return areas
        }

        /// @brief 按给定起始偏移、目标宽度与是否允许溢出来切分下一行的断行器闭包类型。
        private typealias LineBreaker = (Int, CGFloat, Bool) throws -> (line: LineRange, next: Int)?

        /**
         * @brief 为指定硬换行段落预计算所有合法断行点与紧急断字点，返回可重复调用的行切分闭包。
         *
         * 综合考虑 Unicode 分词边界（`CFStringTokenizer`）、`white-space` 空白折叠/换行策略、
         * `word-break: keep-all`/`break-all` 与 `overflow-wrap` 紧急断行策略。
         *
         * @param range 当前硬段落的布局文本 UTF-16 范围。
         * @param typesetter 用于测量行宽的 SVG 排版器。
         * @param text 布局属性字符串。
         * @param source 布局文本的 `NSString` 视图。
         * @param vertical 是否为竖排书写模式。
         * @return 可按需为任意剩余起点与宽度切分单行的 `LineBreaker` 闭包。
         * @throws 任务取消时抛出错误。
         */
        private static func lineBreaker(for range: Range<Int>, typesetter: SVGShaper,
                                        text: NSAttributedString, source: NSString, vertical: Bool) throws -> LineBreaker {
            guard !range.isEmpty else { return { _, _, _ in nil } }
            typealias Space = EBookTextBuilder.Whitespace
            typealias Policy = EBookTypography.SVGWrapPolicy
            func whitespace(at offset: Int) -> Space {
                let value = text.attribute(EBookTypography.svgWhitespace, at: offset, effectiveRange: nil) as? Int
                return value.flatMap(Space.init(rawValue:)) ?? .normal
            }
            func policy(at offset: Int) -> Policy {
                .init(rawValue: text.attribute(EBookTypography.svgWrapPolicy, at: offset, effectiveRange: nil) as? Int ?? 0)
            }
            func isSpace(at offset: Int) -> Bool {
                let unit = source.character(at: offset)
                return unit == 0x20 || unit == 0x09
            }
            func canWrap(at end: Int) -> Bool {
                whitespace(at: end - 1).wraps || whitespace(at: end).wraps
            }
            func isEastAsian(at offset: Int) -> Bool {
                let cluster = source.rangeOfComposedCharacterSequence(at: offset)
                guard let scalar = source.substring(with: cluster).unicodeScalars.first else { return false }
                switch scalar.value {
                case 0x2e80...0x2fdf, 0x3005...0x3007, 0x3040...0x30ff, 0x3100...0x312f, 0x31a0...0x31bf,
                    0x31f0...0x31ff, 0x3400...0x9fff, 0xac00...0xd7ff, 0xf900...0xfaff, 0xff66...0xff9f, 0x20000...0x323af:
                    return true
                default: return false
                }
            }
            func lineRange(from start: Int, to end: Int) -> LineRange {
                var lower = start
                var upper = end
                while lower < upper, isSpace(at: lower), !whitespace(at: lower).preservesSpaces { lower += 1 }
                while upper > lower, isSpace(at: upper - 1), !whitespace(at: upper - 1).preservesSpaces { upper -= 1 }
                var alignmentEnd = upper
                while alignmentEnd > lower, isSpace(at: alignmentEnd - 1), whitespace(at: alignmentEnd - 1).hangsAtLineEnd {
                    alignmentEnd -= 1
                }
                return .init(drawing: lower..<upper, alignmentEnd: alignmentEnd)
            }

            var available: Set<Int> = [range.upperBound]
            if let tokenizer = CFStringTokenizerCreate(nil, source as CFString,
                CFRange(location: range.lowerBound, length: range.count), kCFStringTokenizerUnitLineBreak, nil) {
                while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
                    try Task.checkCancellation()
                    let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                    let end = token.location + token.length
                    guard range.lowerBound < end, end < range.upperBound, canWrap(at: end) else { continue }
                    let keep = policy(at: end - 1).contains(.keepAll) || policy(at: end).contains(.keepAll)
                    if !keep || !isEastAsian(at: end - 1) || !isEastAsian(at: end) { available.insert(end) }
                }
            }
            var emergency: Set<Int> = []
            text.enumerateAttributes(in: NSRange(range)) { attributes, span, stop in
                if Task.isCancelled {
                    stop.pointee = true
                    return
                }
                let policy = Policy(rawValue: attributes[EBookTypography.svgWrapPolicy] as? Int ?? 0)
                let whitespace = (attributes[EBookTypography.svgWhitespace] as? Int).flatMap(Space.init(rawValue:)) ?? .normal
                guard whitespace.wraps, whitespace == .breakSpaces || !policy.isDisjoint(with: [.breakAll, .emergency]) else { return }
                var offset = span.location
                while offset < NSMaxRange(span), !Task.isCancelled {
                    let end = NSMaxRange(source.rangeOfComposedCharacterSequence(at: offset))
                    offset = end
                    guard end <= NSMaxRange(span), end < range.upperBound, canWrap(at: end) else { continue }
                    if policy.contains(.breakAll) || (whitespace == .breakSpaces && isSpace(at: end - 1)) { available.insert(end) }
                    if policy.contains(.emergency) { emergency.insert(end) }
                }
            }
            try Task.checkCancellation()
            let breaks = available.sorted()
            let fallback = emergency.sorted()
            return { start, width, allowOverflow in
                guard start < range.upperBound else { return nil }
                try Task.checkCancellation()
                func afterStart(in candidates: [Int]) -> Int {
                    var lower = 0
                    var upper = candidates.count
                    while lower < upper {
                        let middle = (lower + upper) / 2
                        if candidates[middle] <= start { lower = middle + 1 }
                        else { upper = middle }
                    }
                    return lower
                }
                let next = afterStart(in: breaks)
                let nextFallback = afterStart(in: fallback)
                // The final authored boundary is always available, even for an overlong unbreakable word.
                let first = breaks[next]
                var measurements: [Int: CGFloat] = [:]
                func fits(_ end: Int) throws -> Bool {
                    if let cached = measurements[end] { return cached <= width + 0.01 }
                    let line = lineRange(from: start, to: end)
                    let measured = line.drawing.lowerBound..<line.alignmentEnd
                    let advance = try inlineAdvance(in: measured, typesetter: typesetter, source: source, vertical: vertical)
                    measurements[end] = advance
                    return advance <= width + 0.01
                }
                let end: Int
                if let candidate = try lastFittingBreak(in: breaks, from: next, before: range.upperBound + 1, fits: fits) {
                    end = candidate
                } else if let candidate = try lastFittingBreak(in: fallback, from: nextFallback, before: first, fits: fits) {
                    end = candidate
                } else if !allowOverflow {
                    return nil
                } else if nextFallback < fallback.count, fallback[nextFallback] < first {
                    // Advance by a whole grapheme even if it is wider than the available measure.
                    end = fallback[nextFallback]
                } else {
                    end = first
                }
                return (lineRange(from: start, to: end), end)
            }
        }

        /**
         * @brief 在固定内联宽度限制下对单个硬段落执行贪心自动换行，返回所有切分出的视觉行。
         *
         * @param range 硬段落的布局文本 UTF-16 范围。
         * @param width 可用的最大内联宽度。
         * @param typesetter 用于测量行宽的 SVG 排版器。
         * @param text 布局属性字符串。
         * @param source 布局文本的 `NSString` 视图。
         * @param vertical 是否为竖排书写模式。
         * @return 换行后的行区间数组。
         * @throws 任务取消时抛出错误。
         */
        private static func wrappedLines(_ range: Range<Int>, width: CGFloat, typesetter: SVGShaper,
                                         text: NSAttributedString, source: NSString, vertical: Bool) throws -> [LineRange] {
            guard !range.isEmpty else { return [.init(drawing: range, alignmentEnd: range.upperBound)] }
            let nextLine = try lineBreaker(for: range, typesetter: typesetter, text: text, source: source, vertical: vertical)
            var lines: [LineRange] = []
            var start = range.lowerBound
            while let next = try nextLine(start, width, true) {
                lines.append(next.line)
                start = next.next
            }
            return lines
        }

        /**
         * @brief 将多个硬段落依次排布到 `ShapeFlow` 定义的一系列几何区域中，动态探测可用行带并处理区域换行与两端对齐。
         *
         * @param hardLines 预先按硬换行拆分的布局段落范围数组。
         * @param shape 目标区域路径与默认对齐配置。
         * @param axes 从内联/交叉排版空间到 SVG 用户空间的轴变换。
         * @param mode 当前书写模式。
         * @param typesetter 当前后端的 SVG 排版器。
         * @param text 布局属性字符串。
         * @param source 布局文本的 `NSString` 视图。
         * @param paragraphAlignments 段落起始偏移到独立对齐方式的覆盖映射（用于 `<flowPara>`）。
         * @param regionBreaks 触发强制切换至下一个流区域的布局偏移列表（用于 `<flowRegionBreak>`）。
         * @return 排入区域内的所有定位行区间列表。
         * @throws 任务取消时抛出错误。
         */
        private static func shapeLines(_ hardLines: [Range<Int>], shape: ShapeFlow, axes: CGAffineTransform,
                                       mode: EBookWritingMode, typesetter: SVGShaper,
                                       text: NSAttributedString, source: NSString,
                                       paragraphAlignments: [Int: FlowAlignment], regionBreaks: [Int]) throws -> [LineRange] {
            let vertical = mode != .horizontal
            let reverse = mode == .verticalLeftToRight
            let advance: CGFloat = reverse ? -1 : 1
            var paragraph = 0
            var offset = hardLines[0].lowerBound
            var nextRegionBreak = regionBreaks.startIndex
            var alignment = shape.alignment
            var nextLine = try lineBreaker(for: hardLines[0], typesetter: typesetter, text: text, source: source, vertical: vertical)
            var result: [LineRange] = []
            // Very large authored transforms can leave long stretches that contain no available text line.
            var remainingBands = 32_768
            for path in shape.areas {
                try Task.checkCancellation()
                let area = EBookSVGClips.map(path, through: axes.inverted())
                let bounds = area.boundingBoxOfPath
                guard !bounds.isEmpty, !bounds.isInfinite else { continue }
                let contour = FlowContour(area)
                var start = reverse ? bounds.maxY : bounds.minY
                var lastEmpty: CGFloat?
                while paragraph < hardLines.count, remainingBands > 0 {
                    if nextRegionBreak < regionBreaks.endIndex, offset >= regionBreaks[nextRegionBreak] {
                        nextRegionBreak += 1
                        break
                    }
                    remainingBands -= 1
                    try Task.checkCancellation()
                    let hardLine = hardLines[paragraph]
                    if let override = paragraphAlignments[hardLine.lowerBound] { alignment = override }
                    func fitBand(at begin: CGFloat) throws -> (lines: [LineRange], end: Int, height: CGFloat)? {
                        var metrics = lineMetrics(nil, at: offset..<offset, in: text, vertical: vertical)
                        while true {
                            let height = max(1, metrics.above + metrics.below)
                            let far = begin + advance * height
                            guard far >= bounds.minY - 0.001, far <= bounds.maxY + 0.001 else { return nil }
                            guard !hardLine.isEmpty else { return ([], offset, height) }
                            let band = CGRect(x: bounds.minX, y: min(begin, far), width: bounds.width, height: height)
                            let spans = contour.spans(in: band)
                            let ordered = alignment.rightToLeft ? Array(spans.reversed()) : spans
                            var actual = metrics
                            var next = offset
                            var lines: [LineRange] = []
                            for span in ordered where next < hardLine.upperBound {
                                let width = span.upperBound - span.lowerBound
                                guard let fitted = try nextLine(next, width, false) else { continue }
                                var row = fitted.line
                                let line: NativeLine? = typesetter.native(row.drawing)
                                var hbRow: HBLine?
                                if !vertical, !row.drawing.isEmpty, case let .hb(body, _) = typesetter {
                                    hbRow = try body.svgRow(row.drawing)
                                }
                                let measure = lineMetrics(line, hb: hbRow, at: row.drawing, in: text, vertical: vertical)
                                actual.above = max(actual.above, measure.above)
                                actual.below = max(actual.below, measure.below)
                                row.origin = CGPoint(x: span.lowerBound + width * alignment.anchor, y: begin + advance * metrics.above)
                                row.alignment = alignment
                                if alignment.justifies, !vertical, fitted.next < hardLine.upperBound { row.justificationWidth = width }
                                lines.append(row)
                                next = fitted.next
                            }
                            // Larger type can increase the row height and narrow the available spans.
                            if actual.above <= metrics.above + 0.001, actual.below <= metrics.below + 0.001 {
                                return (lines, next, height)
                            }
                            metrics = actual
                        }
                    }
                    guard var row = try fitBand(at: start) else { break }
                    if row.lines.isEmpty, !hardLine.isEmpty {
                        lastEmpty = start
                        start += advance * max(1, row.height / 4)
                        continue
                    }
                    if var empty = lastEmpty {
                        // Find the contour's first usable line band between the original probes.
                        while abs(start - empty) > 0.025 {
                            let middle = (empty + start) / 2
                            if let fitted = try fitBand(at: middle), !fitted.lines.isEmpty {
                                start = middle
                                row = fitted
                            } else {
                                empty = middle
                            }
                        }
                        lastEmpty = nil
                    }
                    result.append(contentsOf: row.lines)
                    offset = row.end
                    start += advance * row.height
                    if offset >= hardLine.upperBound {
                        paragraph += 1
                        if paragraph < hardLines.count {
                            offset = hardLines[paragraph].lowerBound
                            nextLine = try lineBreaker(for: hardLines[paragraph], typesetter: typesetter,
                                                       text: text, source: source, vertical: vertical)
                        }
                    }
                }
                if paragraph == hardLines.count || remainingBands == 0 { break }
            }
            return result
        }

        /**
         * @brief 使用指数倍增探测加二分查找，在有序断行候选表中寻找不超过 `limit` 且仍满足 `fits` 的最后一个断行点。
         *
         * @param breaks 升序排列的候选断行偏移数组。
         * @param first 在 `breaks` 中开始搜索的起始下标。
         * @param limit 允许断行偏移的开区间上界。
         * @param fits 判断截止到给定偏移的文本是否能容纳于当前行的谓词。
         * @return 满足条件的最远断行偏移；若连首个候选也不满足则返回 `nil`。
         * @throws `fits` 抛出错误时向上传播。
         */
        private static func lastFittingBreak(in breaks: [Int], from first: Int, before limit: Int,
                                             fits: (Int) throws -> Bool) rethrows -> Int? {
            var lower = first - 1
            var upper = first
            var step = 1
            // Look ahead only as far as this line can fit before refining the break.
            while upper < breaks.count, breaks[upper] < limit, try fits(breaks[upper]) {
                lower = upper
                upper = min(breaks.count, first + step)
                step *= 2
            }
            while upper - lower > 1 {
                let mid = (lower + upper) / 2
                if breaks[mid] < limit, try fits(breaks[mid]) { lower = mid }
                else { upper = mid }
            }
            return lower >= first ? breaks[lower] : nil
        }

        /**
         * @brief 测量指定布局文本范围在当前书写模式下的内联总步进宽度（竖排模式计入竖排步进校正）。
         *
         * @param range 布局文本 UTF-16 范围。
         * @param typesetter 当前后端的 SVG 排版器。
         * @param source 布局文本 `NSString` 视图。
         * @param vertical 是否为竖排模式。
         * @return 内联步进总长度。
         * @throws 竖排簇塑形过程中任务取消时抛出错误。
         */
        private static func inlineAdvance(in range: Range<Int>, typesetter: SVGShaper, source: NSString,
                                          vertical: Bool) throws -> CGFloat {
            guard !range.isEmpty else { return 0 }
            if !vertical, case let .hb(body, _) = typesetter {
                return try body.svgRow(range).advance
            }
            let line: NativeLine? = typesetter.native(range)
            #if !EBOOK_HB_ONLY
            if !vertical, let line { return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) }
            #endif
            let clusters = try typesetter.clusters(line, in: range, string: source, measureAdvance: true, vertical: vertical)
            let bounds = clusters.reduce(CGRect.null) { $0.union($1.bounds) }
            let extra = clusters.reduce(CGFloat.zero) { $0 + $1.bounds.width * ($1.advanceScale - 1) }
            return bounds.isNull ? 0 : bounds.width + extra
        }

        /**
         * @brief 读取样式表中大小写不敏感的 `textLength` 属性值。
         *
         * @param style 元素属性字典。
         * @return `textLength` 原始字符串；未设置时返回 `nil`。
         */
        private func textLength(_ style: [String: String]) -> String? {
            style["textLength"] ?? style["textlength"]
        }

        /**
         * @brief 解析 `<textPath>` 的内联 `path` 或引用形状元素，生成变换后的参数化 `TextPath`。
         *
         * @param style `<textPath>` 的合并属性表。
         * @param viewBox 当前 SVG `viewBox` 矩形。
         * @param em 当前字体字号。
         * @return 构造成功的 `TextPath`；路径无效或无法解析时返回 `nil`。
         */
        private func textPath(_ style: [String: String], viewBox: CGRect, em: CGFloat) -> TextPath? {
            if let inline = inlineTextPath(style, em: em) { return inline }
            guard let source = textPathSource(style["href"], in: chapter, css: css, resources: svgResources),
                  let shape = svgShape(source.element, viewport: viewBox.size, attributes: source.properties),
                  let transform = svgTransform(source.element, style: source.properties, view: viewBox,
                                               em: em, cssTransform: source.authoredTransform, shape: shape, pageViewport: chapter.fixedPageSize) else { return nil }
            // The curve uses the text viewport and carries only the referenced element's own transform.
            let geometry = EBookSVGClips.map(shape, through: transform)
            return TextPath(path: geometry, startOffset: style["startOffset"], authorLength: source.authorLength,
                            em: em, reversed: style["side"] == "right")
        }

        /**
         * @brief 执行 SVG 文本的完整字素簇级排版管线。
         *
         * 统一处理逐字符绝对/相对坐标、逐字符旋转、竖排与双向文本、自动换行与省略号截断、
         * 区域流排版、`textLength` 伸缩与 `<textPath>` 沿路径对齐/弯曲变形。
         *
         * @param sourceRange 文本根元素的源文本 UTF-16 范围。
         * @param nodes 文本根及其所有后代节点的元组列表（元素、源范围、合并样式）。
         * @param typesetter 当前后端的 SVG 排版器。
         * @param source 源文本 `NSString` 视图。
         * @param text 布局属性字符串。
         * @param layoutRange 源范围到布局范围的映射闭包。
         * @param transform 文本局部空间到页面空间的仿射变换。
         * @param clip 页面空间裁切矩形。
         * @param link 继承的超链接目标。
         * @param viewBox 当前生效的 `viewBox` 矩形。
         * @param mode 当前书写模式。
         * @param wrapping 可选的 `inline-size` 自动换行配置。
         * @param shape 可选的 `shape-inside`/`flowRoot` 区域流配置。
         * @param ellipsis 启用省略号时预实例化的省略号属性字符串。
         * @param bitmapClips 可选的位图字形轮廓追踪缓存器。
         * @return 生成的定位文本图层数组、颜料分块索引区间、可选的容器裁切路径与溢出省略号标记列表。
         * @throws 任务取消或字形轮廓提取出错时抛出错误。
         */
        private func svgPositionedClusters(in sourceRange: Range<Int>,
                                           nodes: [(EBookChapter.Element, Range<Int>, [String: String])],
                                           typesetter: SVGShaper, source: NSString, text: NSAttributedString,
                                           layoutRange: (Range<Int>) -> Range<Int>, transform: CGAffineTransform, clip: CGRect,
                                           link: EBookChapter.Link?, viewBox: CGRect,
                                           mode: EBookWritingMode, wrapping: InlineWrap?, shape: ShapeFlow?,
                                           ellipsis: NSAttributedString?, bitmapClips: BitmapGlyphClips?)
            throws -> ([Layer], [Range<Int>], CGPath?, [OverflowMarker]) {
            let viewport = viewBox.size
            let vertical = mode != .horizontal
            let automaticallyWrapped = wrapping != nil || shape != nil
            // Work in inline/cross coordinates so anchoring, text length and path layout share the same logic.
            let axes = vertical ? CGAffineTransform(rotationAngle: .pi / 2) : .identity
            let range = layoutRange(sourceRange)
            guard !range.isEmpty, range.upperBound <= text.length else { return ([], [], nil, []) }
            let layoutSource = text.string as NSString
            var entries: [TextPosition] = []
            var hardLines: [Range<Int>] = []
            var start = sourceRange.lowerBound
            var offset = sourceRange.lowerBound
            for scalar in source.substring(with: NSRange(sourceRange)).unicodeScalars {
                let next = offset + (scalar.value > 0xffff ? 2 : 1)
                let span = offset..<next
                offset = next
                switch scalar.value {
                case 0x0a:
                    hardLines.append(layoutRange(start..<span.lowerBound))
                    start = span.upperBound
                case 0x00ad, 0x061c, 0x200e...0x200f, 0x202a...0x202e, 0x2066...0x2069: continue
                default: break
                }
                entries.append(.init(source: span, layoutOffset: layoutRange(span).lowerBound))
            }
            hardLines.append(layoutRange(start..<sourceRange.upperBound))
            func insertionIndex(for offset: Int, inLayout: Bool = false) -> Int {
                var low = 0
                var high = entries.count
                while low < high {
                    let mid = (low + high) / 2
                    let position = inLayout ? entries[mid].layoutOffset : entries[mid].source.lowerBound
                    if position < offset { low = mid + 1 }
                    else { high = mid }
                }
                return low
            }
            var textPaths: [Int: (path: TextPath, stretches: Bool)] = [:]
            var lengths: [TextLength] = []
            for (nodeIndex, (node, bounds, style)) in nodes.enumerated() where shape == nil {
                try Task.checkCancellation()
                let start = insertionIndex(for: bounds.lowerBound)
                let end = insertionIndex(for: bounds.upperBound)
                let lists = svgCoordinates.map { textList(style[$0]) }
                let rotations = textList(style["rotate"]).compactMap(textAngle)
                var glyphPositions: [Int: CGFloat]?
                if start < end, range.contains(entries[start].layoutOffset) {
                    let value = EBookFont.read(text, at: entries[start].layoutOffset)
                    let em = value?.size ?? 16
                    if node.name == "textpath", let path = textPath(style, viewBox: viewBox, em: em) {
                        textPaths[nodeIndex] = (path, style["method"] == "stretch")
                    }
                    if wrapping == nil,
                       let advance = length(textLength(style), relative: vertical ? viewport.height : viewport.width, em: em), advance >= 0,
                       source.rangeOfCharacter(from: .newlines, range: NSRange(bounds)).location == NSNotFound {
                        let adjust = style["lengthAdjust"] ?? style["lengthadjust"]
                        lengths.append(TextLength(range: layoutRange(bounds), advance: advance,
                                                  scaleGlyphs: adjust?.lowercased() == "spacingandglyphs",
                                                  rightToLeft: !vertical && style["direction"] == "rtl"))
                    }
                    if !automaticallyWrapped, !vertical, (node.name == "text" || node.name == "tspan"),
                       style["direction"] != "rtl", style["text-anchor"] == nil || style["text-anchor"] == "start",
                       style["rotate"] == nil, textLength(style) == nil,
                       children[node.path, default: []].isEmpty,
                       lists[0].count >= 6, lists[0].count < end - start,
                       lists[1].count <= 1, lists[2].isEmpty, lists[3].isEmpty,
                       entries[(start + 1)..<end].allSatisfy({ $0.x == nil && $0.y == nil }) {
                        let span = layoutRange(bounds)
                        if !span.isEmpty, span.upperBound <= text.length,
                           layoutSource.rangeOfCharacter(from: .newlines, range: NSRange(span)).location == NSNotFound {
                            glyphPositions = try Self.authoredGlyphPositions(lists[0], in: span, source: layoutSource,
                                                                            typesetter: typesetter, em: em)
                        }
                    }
                }
                let endOfPositions = wrapping == nil ? end : min(end, 1)
                for index in start..<max(start, endOfPositions) {
                    let ordinal = index - start
                    let layout = entries[index].layoutOffset
                    guard range.contains(layout) else { continue }
                    let font = EBookFont.read(text, at: layout)
                    let em = font?.size ?? 16
                    func coordinate(_ slot: Int, relative: CGFloat) -> CGFloat? {
                        guard lists[slot].indices.contains(ordinal) else { return nil }
                        return length(String(lists[slot][ordinal]), relative: relative, em: em)
                    }
                    let x = glyphPositions == nil ? coordinate(0, relative: viewport.width) : glyphPositions?[layout]
                    let y = coordinate(1, relative: viewport.height)
                    let inline = vertical ? y : x
                    let cross = vertical ? x.map { -$0 } : y
                    if let inline, wrapping == nil || entries[index].x == nil { entries[index].x = inline }
                    if let cross, wrapping == nil || entries[index].y == nil { entries[index].y = cross }
                    if wrapping == nil {
                        if let dx = coordinate(2, relative: viewport.width) {
                            if vertical { entries[index].delta.y = -dx }
                            else { entries[index].delta.x = dx }
                        }
                        if let dy = coordinate(3, relative: viewport.height) {
                            if vertical { entries[index].delta.x = dy }
                            else { entries[index].delta.y = dy }
                        }
                        if !rotations.isEmpty { entries[index].angle = rotations[min(ordinal, rotations.count - 1)] }
                    }
                    entries[index].anchor = switch style["text-anchor"] {
                    case "middle": 0.5
                    case "end": 1
                    default: 0
                    }
                    entries[index].rightToLeft = !vertical && style["direction"] == "rtl"
                    if node.name == "textpath" { entries[index].path = nodeIndex }
                }
            }

            var resolved: [TextCluster] = []
            var lineOffset: CGFloat = 0
            var previousBelow: CGFloat = 0
            let lines: [LineRange]
            if let shape {
                var alignments: [Int: FlowAlignment] = [:]
                var regionBreaks: [Int] = []
                for (node, bounds, style) in nodes where EBookMarkup.svgFlowBlocks.contains(node.name) {
                    let span = layoutRange(bounds)
                    if node.name == "flowregionbreak" { regionBreaks.append(span.upperBound) }
                    else if !span.isEmpty { alignments[span.lowerBound] = FlowAlignment(style, mode: mode) }
                }
                lines = try Self.shapeLines(hardLines, shape: shape, axes: axes, mode: mode, typesetter: typesetter,
                                            text: text, source: layoutSource, paragraphAlignments: alignments,
                                            regionBreaks: regionBreaks.sorted())
            } else if let wrapping {
                lines = try hardLines.flatMap {
                    try Self.wrappedLines($0, width: wrapping.width, typesetter: typesetter,
                                          text: text, source: layoutSource, vertical: vertical)
                }
            } else {
                lines = hardLines.map { LineRange(drawing: $0, alignmentEnd: $0.upperBound) }
            }
            for (lineIndex, row) in lines.enumerated() {
                try Task.checkCancellation()
                let actual = row.drawing
                var line: NativeLine? = typesetter.native(actual)
                #if !EBOOK_HB_ONLY
                if let original = line, let width = row.justificationWidth {
                    line = CTLineCreateJustifiedLine(original, 1, Double(width)) ?? original
                }
                #endif
                let measureAdvance = vertical || !lengths.isEmpty
                var clusters = try typesetter.clusters(line, in: actual, string: layoutSource,
                    measureAdvance: measureAdvance, vertical: vertical, justifiedTo: row.justificationWidth)
                if shape == nil, lines.count > 1 {
                    let metrics = Self.lineMetrics(line, hb: clusters.first?.hb?.row, at: actual, in: text, vertical: vertical)
                    if lineIndex > 0 { lineOffset += previousBelow + metrics.above }
                    previousBelow = metrics.below
                }
                guard !actual.isEmpty else { continue }
                if !automaticallyWrapped {
                    var boundaries: [Int] = []
                    for cluster in clusters where cluster.range.count > 1 {
                        let start = insertionIndex(for: cluster.range.lowerBound + 1, inLayout: true)
                        let end = insertionIndex(for: cluster.range.upperBound, inLayout: true)
                        for entry in entries[start..<end] {
                            if entry.x != nil || (entry.y != nil && entry.path == nil),
                               layoutSource.rangeOfComposedCharacterSequence(at: entry.layoutOffset).location == entry.layoutOffset {
                                boundaries.append(entry.layoutOffset - actual.lowerBound)
                            }
                        }
                    }
                    if !boundaries.isEmpty {
                        // Keep shaping within a chunk, but prevent a ligature from crossing an authored position.
                        let rowText = NSMutableAttributedString(attributedString: text.attributedSubstring(from: NSRange(actual)))
                        let local = 0..<rowText.length
                        let key = NSAttributedString.Key("ReaderSVGTextChunk")
                        for (index, start) in boundaries.enumerated() {
                            let end = index + 1 < boundaries.count ? boundaries[index + 1] : local.upperBound
                            rowText.addAttribute(key, value: index, range: NSRange(start..<end))
                        }
                        let localShaper = try typesetter.replacingText(rowText)
                        line = localShaper.native(local)
                        clusters = try localShaper.clusters(line, in: local, string: rowText.string as NSString,
                                                           measureAdvance: measureAdvance, vertical: vertical)
                        let projection = EBookLayout.InlineProjection(spans: [.init(local: local, original: actual)])
                        for index in clusters.indices {
                            let range = clusters[index].range
                            clusters[index].range = (range.lowerBound + actual.lowerBound)..<(range.upperBound + actual.lowerBound)
                            clusters[index].projection = projection
                        }
                    }
                }
                var offsets = [CGFloat](repeating: 0, count: clusters.count)
                if vertical, clusters.contains(where: { $0.advanceScale != 1 }) {
                    var advance: CGFloat = 0
                    for index in clusters.indices.sorted(by: { clusters[$0].bounds.minX < clusters[$1].bounds.minX }) {
                        let cluster = clusters[index]
                        offsets[index] = advance
                        advance += cluster.bounds.width * (cluster.advanceScale - 1)
                    }
                }
                // A combining mark or the trailing part of a ligature can pass a relative adjustment to the next cluster.
                var entryIndex = insertionIndex(for: actual.lowerBound, inLayout: true)
                let endIndex = insertionIndex(for: actual.upperBound, inLayout: true)
                var relativeX: CGFloat = 0
                for (index, cluster) in clusters.enumerated() {
                    try Task.checkCancellation()
                    guard entryIndex < endIndex else { break }
                    var carry = CGPoint.zero
                    while entryIndex + 1 < endIndex, entries[entryIndex].layoutOffset < cluster.range.lowerBound {
                        carry.x += entries[entryIndex].delta.x
                        carry.y += entries[entryIndex].delta.y
                        entryIndex += 1
                    }
                    let entry = entries[entryIndex]
                    relativeX += carry.x + entry.delta.x
                    let baseline = text.attribute(EBookTypography.svgBaselineOffset, at: cluster.range.lowerBound,
                                                  effectiveRange: nil) as? CGFloat ?? 0
                    let block = mode == .verticalLeftToRight ? -lineOffset : lineOffset
                    resolved.append(TextCluster(glyphs: cluster, line: line, lineIndex: lineIndex, blockOffset: block,
                                                position: entry, carry: carry, relativeX: relativeX,
                                                baselineOffset: baseline, alignsLine: cluster.range.lowerBound < row.alignmentEnd,
                                                shift: offsets[index], scale: cluster.advanceScale))
                    entryIndex += 1
                }
            }
            if !lengths.isEmpty { try adjustTextLengths(lengths, clusters: &resolved) }

            var chunk: [(text: TextCluster, origin: CGPoint)] = []
            var layers: [Layer] = []
            var chunks: [Range<Int>] = []
            var markers: [OverflowMarker] = []
            var ellipsisGlyph: (line: NativeLine?, cluster: PositionedText.Cluster, baseline: CGFloat)?
            var enclosing = CGRect.null
            var cursor = CGPoint.zero
            var originX: CGFloat = 0
            var lineStart: CGFloat = 0
            var lengthShift: CGFloat = 0
            var anchor: CGFloat = 0
            var anchorDirection = false
            var activePath: Int?
            var activeLine: Int?
            // A kept line break counts in the author’s coordinate lists even though it draws no glyph.
            var blockOrigin = CGPoint(x: entries.first?.x ?? 0, y: entries.first?.y ?? 0)
            func finishChunk() throws {
                guard !chunk.isEmpty else { return }
                let start = layers.count
                var shift = enclosing.isNull ? 0 : originX - (enclosing.minX + enclosing.width * anchor)
                var retained: Set<Int>?
                if let wrapping, let ellipsis, enclosing.width > wrapping.width + 0.01 {
                    if ellipsisGlyph == nil {
                        let tokenShaper = try typesetter.replacingText(ellipsis)
                        let line: NativeLine? = tokenShaper.native(0..<ellipsis.length)
                        let clusters = try tokenShaper.clusters(line, in: 0..<ellipsis.length,
                            string: ellipsis.string as NSString, measureAdvance: true, vertical: vertical)
                        if let cluster = clusters.first {
                            let baseline = ellipsis.attribute(EBookTypography.svgBaselineOffset, at: 0, effectiveRange: nil)
                                as? CGFloat ?? 0
                            ellipsisGlyph = (line, cluster, baseline)
                        }
                    }
                    if let token = ellipsisGlyph {
                        let minimum = originX - wrapping.width * anchor
                        let maximum = minimum + wrapping.width
                        shift = anchorDirection ? maximum - enclosing.maxX : minimum - enclosing.minX
                        let width = token.cluster.bounds.width * token.cluster.advanceScale
                        let cells = chunk.map { text, origin in text.cell.offsetBy(dx: origin.x - text.x + shift, dy: 0) }
                        // Bidi runs use visual order so an overflowing run is elided at the line's inline end.
                        let order = chunk.indices.filter { chunk[$0].text.alignsLine }.sorted {
                            anchorDirection ? cells[$0].maxX > cells[$1].maxX : cells[$0].minX < cells[$1].minX
                        }
                        var visible: Set<Int> = []
                        var trailing = anchorDirection ? maximum : minimum
                        for index in order {
                            try Task.checkCancellation()
                            let cell = cells[index]
                            let edge = anchorDirection ? min(trailing, cell.minX) : max(trailing, cell.maxX)
                            let fits = anchorDirection ? edge - width >= minimum - 0.01 : edge + width <= maximum + 0.01
                            if !visible.isEmpty, !fits { break }
                            // Keep at least the first grapheme and let the wrapping area's clip trim it if needed.
                            visible.insert(index)
                            trailing = edge
                        }
                        if anchorDirection ? trailing > minimum : trailing < maximum {
                            let x = anchorDirection ? trailing - width : trailing
                            let map = CGAffineTransform(translationX: x, y: cursor.y + token.baseline)
                                .scaledBy(x: token.cluster.advanceScale, y: 1)
                                .translatedBy(x: -token.cluster.bounds.minX, y: 0)
                                .concatenating(axes).concatenating(transform)
                            let marker = PositionedText(line: token.line, baseline: .zero, transform: map, cluster: token.cluster)
                            var hidden: [Range<Int>] = []
                            for index in chunk.indices where !visible.contains(index) {
                                let range = chunk[index].text.glyphs.range
                                if let last = hidden.last, last.upperBound == range.lowerBound {
                                    hidden[hidden.count - 1] = last.lowerBound..<range.upperBound
                                } else {
                                    hidden.append(range)
                                }
                            }
                            markers.append(.init(text: marker, hidden: hidden))
                        }
                        retained = visible
                    }
                }
                for (index, entry) in chunk.enumerated() {
                    let (text, origin) = entry
                    guard text.scale > 0, retained?.contains(index) != false else { continue }
                    let cluster = text.glyphs
                    let pivot = text.pivot
                    let angle = text.position.angle
                    var map: CGAffineTransform
                    if let activePath {
                        let offset = (cluster.bounds.midX - pivot) * text.scale
                        let advance = origin.x + shift + offset
                        guard let placement = textPaths[activePath], let sample = placement.path.position(at: advance, anchor: anchor)
                            else { continue }
                        if placement.stretches, let subpath = placement.path.subpath(at: advance, anchor: anchor) {
                            let strip = CGAffineTransform(translationX: origin.x + shift, y: origin.y)
                                .rotated(by: angle).scaledBy(x: text.scale, y: 1).translatedBy(x: -pivot, y: 0)
                            let extent = cluster.bounds.applying(strip)
                            let warp = TextWarp(path: placement.path, subpath: subpath, stripTransform: strip,
                                                pageTransform: transform, advanceBounds: extent.minX...extent.maxX,
                                                readingAdvance: enclosing.isNull ? advance : enclosing.midX + shift)
                            var positioned = PositionedText(line: text.line, baseline: .zero, transform: .identity, cluster: cluster)
                            var glyphs: [(CGPath, CGColor)] = []
                            try positioned.glyphOutlines(bitmapClips: bitmapClips) { outline, attributes in
                                let value = attributes[TextAttribute.foregroundColor] as AnyObject?
                                let color = value.flatMap { CFGetTypeID($0) == CGColor.typeID ? ($0 as! CGColor) : nil }
                                glyphs.append((warp.outline(outline), color ?? CGColor(gray: 0, alpha: 1)))
                            }
                            if !glyphs.isEmpty {
                                positioned.warp = warp
                                positioned.warpedGlyphs = glyphs
                                layers.append(.init(content: .positionedText(positioned), clip: clip, link: link))
                                continue
                            }
                        }
                        map = CGAffineTransform(translationX: sample.point.x, y: sample.point.y)
                            .rotated(by: sample.angle).translatedBy(x: -offset, y: origin.y)
                    } else {
                        map = CGAffineTransform(translationX: origin.x + shift, y: origin.y)
                    }
                    map = map.rotated(by: angle).scaledBy(x: text.scale, y: 1)
                        .translatedBy(x: -pivot, y: 0)
                    if activePath == nil { map = map.concatenating(axes) }
                    map = map.concatenating(transform)
                    layers.append(.init(content: .positionedText(.init(line: text.line, baseline: .zero, transform: map,
                                                                         cluster: cluster)), clip: clip, link: link))
                }
                if start < layers.count { chunks.append(start..<layers.count) }
                chunk.removeAll(keepingCapacity: true)
                enclosing = .null
            }
            for text in resolved {
                try Task.checkCancellation()
                let entry = text.position
                let beginsLine = activeLine != text.lineIndex
                if beginsLine {
                    try finishChunk()
                    cursor = lines[text.lineIndex].origin ?? CGPoint(x: blockOrigin.x, y: blockOrigin.y + text.blockOffset)
                    activePath = nil
                    activeLine = text.lineIndex
                }
                cursor.x += text.carry.x
                cursor.y += text.carry.y
                let pathChanged = activePath != entry.path
                let startsPositionedChunk = !automaticallyWrapped && (entry.x != nil || (entry.y != nil && entry.path == nil))
                if chunk.isEmpty || pathChanged || startsPositionedChunk {
                    let trailing = enclosing.isNull ? cursor.x
                        : (anchorDirection ? enclosing.minX : enclosing.maxX)
                    try finishChunk()
                    if pathChanged {
                        let end = entry.path == nil ? activePath.flatMap { textPaths[$0]?.path.end } : nil
                        cursor = end.map { $0.applying(axes.inverted()) } ?? .zero
                        activePath = entry.path
                    } else {
                        cursor.x = trailing
                    }
                    let flow = lines[text.lineIndex].alignment
                    anchorDirection = flow?.rightToLeft ?? wrapping?.rightToLeft ?? entry.rightToLeft
                    let alignment = wrapping?.anchor ?? entry.anchor
                    anchor = flow?.anchor ?? (anchorDirection ? 1 - alignment : alignment)
                    lineStart = text.pivot
                    lengthShift = text.shift
                    if !automaticallyWrapped {
                        cursor.x = entry.x ?? cursor.x
                        if activePath == nil, let cross = entry.y {
                            cursor.y = cross
                            blockOrigin.y = cursor.y - text.blockOffset
                        }
                    }
                    originX = cursor.x + entry.delta.x
                }
                cursor.x += entry.delta.x
                cursor.y += entry.delta.y
                let origin = CGPoint(x: cursor.x + text.pivot - lineStart + text.shift - lengthShift,
                                     y: cursor.y + text.baselineOffset)
                if text.alignsLine { enclosing = enclosing.union(text.cell.offsetBy(dx: origin.x - text.x, dy: origin.y)) }
                chunk.append((text: text, origin: origin))
            }
            try finishChunk()
            var inlineClip: CGPath?
            if let shape, !layers.isEmpty {
                let area = shape.areas.reduce(CGMutablePath() as CGPath) { $0.union($1) }
                inlineClip = EBookSVGClips.map(area, through: transform)
            } else if let wrapping, wrapping.clips, !layers.isEmpty {
                var map = axes.concatenating(transform)
                let inverse = map.inverted()
                let crossBounds = clip.isInfinite ? layers.reduce(CGRect.null) { bounds, layer in
                    guard case .positionedText(let text) = layer.content else { return bounds }
                    return bounds.union(text.cellBounds.applying(inverse))
                }.insetBy(dx: 0, dy: -32768) : clip.applying(inverse)
                let fraction = wrapping.rightToLeft ? 1 - wrapping.anchor : wrapping.anchor
                let strip = CGRect(x: blockOrigin.x - wrapping.width * fraction, y: crossBounds.minY,
                                   width: wrapping.width, height: crossBounds.height)
                inlineClip = CGPath(rect: strip, transform: &map)
            }
            return (layers, chunks, inlineClip, markers)
        }

        /**
         * @brief 计算指定行或空行在基线之上与基线之下的行高分配量（计入 `svgLineHeight` 与半行距）。
         *
         * @param line 已塑形的 `CTLine`；空行时可为 `nil`。
         * @param range 该行对应的布局文本 UTF-16 范围。
         * @param text 布局属性字符串。
         * @param vertical 是否为竖排模式（竖排以中心基线等分行高）。
         * @return 基线之上（`above`）与基线之下（`below`）的距离元组。
         */
        private static func lineMetrics(_ line: NativeLine?, hb: HBLine? = nil, at range: Range<Int>, in text: NSAttributedString, vertical: Bool)
            -> (above: CGFloat, below: CGFloat) {
            let offset = min(range.lowerBound, text.length - 1)
            let heightKey = EBookTypography.svgLineHeight
            var height = text.attribute(heightKey, at: offset, effectiveRange: nil) as? CGFloat ?? 16
            text.enumerateAttribute(heightKey, in: NSRange(range)) { value, _, _ in
                height = max(height, value as? CGFloat ?? 0)
            }
            guard !vertical else { return (height / 2, height / 2) }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            if let hb {
                ascent = hb.ascent
                descent = hb.descent
            } else if let line {
                #if !EBOOK_HB_ONLY
                CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                #endif
            } else if let value = EBookFont.read(text, at: offset) {
                ascent = value.ascent
                descent = value.descent
            }
            let leading = (height - ascent - descent) / 2
            return (ascent + leading, descent + leading)
        }

        /**
         * @brief 从最内层嵌套 `<tspan>` 到外层 `<text>` 依次应用 SVG `textLength` 间距或字形缩放调整。
         *
         * 内层拥有独立 `textLength` 的子范围作为整体单元平移，不破坏其内部已调整好的字距与缩放。
         *
         * @param lengths 按文档外到内顺序收集的 `TextLength` 约束列表。
         * @param clusters 待原地更新 `shift` 与 `scale` 的字素簇数组。
         * @throws 任务取消时抛出错误。
         */
        private func adjustTextLengths(_ lengths: [TextLength], clusters: inout [TextCluster]) throws {
            struct Unit {
                var range: Range<Int>
                var bounds: CGRect
                let owner: Int?
            }

            func clusterIndex(_ offset: Int) -> Int {
                var lower = 0
                var upper = clusters.count
                while lower < upper {
                    let middle = (lower + upper) / 2
                    if clusters[middle].glyphs.range.lowerBound < offset { lower = middle + 1 }
                    else { upper = middle }
                }
                return lower
            }

            var owners = [Int?](repeating: nil, count: clusters.count)
            var advanceChanges = [CGFloat](repeating: 0, count: clusters.count + 1)
            for index in lengths.indices.reversed() {
                try Task.checkCancellation()
                let length = lengths[index]
                let range = clusterIndex(length.range.lowerBound)..<clusterIndex(length.range.upperBound)
                guard !range.isEmpty else { continue }

                var units: [Unit] = []
                var descendantChange: CGFloat = 0
                for i in range {
                    if i > range.lowerBound {
                        descendantChange += advanceChanges[i]
                        advanceChanges[i] = 0
                    }
                    clusters[i].shift += descendantChange
                    let cell = clusters[i].cell
                    if let owner = owners[i], units.last?.owner == owner {
                        let last = units.count - 1
                        units[last].bounds = units[last].bounds.union(cell)
                        units[last].range = units[last].range.lowerBound..<(i + 1)
                    } else {
                        units.append(Unit(range: i..<(i + 1), bounds: cell, owner: owners[i]))
                    }
                    owners[i] = index
                }

                // Descendants with their own length travel as units and keep their own typography.
                units.sort {
                    if $0.bounds.minX == $1.bounds.minX { return $0.range.lowerBound < $1.range.lowerBound }
                    return $0.bounds.minX < $1.bounds.minX
                }
                let bounds = units.reduce(CGRect.null) { $0.union($1.bounds) }
                var change: CGFloat = 0
                if length.scaleGlyphs {
                    let fixedWidth = units.reduce(CGFloat.zero) { $0 + ($1.owner == nil ? 0 : $1.bounds.width) }
                    let adjustable = bounds.width - fixedWidth
                    if adjustable > 0 {
                        let target = max(length.advance, fixedWidth)
                        let scale = (target - fixedWidth) / adjustable
                        if scale.isFinite {
                            var fixedPrefix: CGFloat = 0
                            for unit in units {
                                let left = unit.bounds.minX
                                let targetLeft = bounds.minX + (left - bounds.minX - fixedPrefix) * scale + fixedPrefix
                                let glyphScale = unit.owner == nil ? scale : 1
                                for i in unit.range {
                                    let x = clusters[i].x
                                    clusters[i].shift += targetLeft + (x - left) * glyphScale - x
                                    clusters[i].scale *= glyphScale
                                }
                                if unit.owner != nil { fixedPrefix += unit.bounds.width }
                            }
                            change = target - bounds.width
                        }
                    }
                } else if units.count > 1 {
                    change = length.advance - bounds.width
                    let leading = length.rightToLeft ? units.count - 1 : 0
                    let step = change / CGFloat(units.count - 1)
                    for (ordinal, unit) in units.enumerated() {
                        for i in unit.range { clusters[i].shift += CGFloat(ordinal - leading) * step }
                    }
                }
                advanceChanges[range.upperBound] += descendantChange + (length.rightToLeft ? -change : change)
            }

            var trailingShift: CGFloat = 0
            for index in clusters.indices {
                trailingShift += advanceChanges[index]
                clusters[index].shift += trailingShift
            }
        }

        /**
         * @brief 识别由外部排版工具导出、以连字塑形字形数（而非标量数）烘焙而成的 `x` 坐标列表。
         *
         * 当确认列表中的逐字坐标与当前后端塑形结果一致且包含拉丁连字时，返回字符偏移到精确 `x` 坐标的映射，
         * 避免按标量逐一对齐导致后续字形整体错位。
         *
         * @param list 作者声明的 `x` 坐标标记子串数组。
         * @param range 节点对应的布局文本范围。
         * @param source 布局文本的 `NSString` 视图。
         * @param typesetter 当前后端的 SVG 排版器。
         * @param em 当前字体字号（用于确定坐标匹配容差）。
         * @return 确认为连字级导出坐标时返回布局偏移到 `x` 坐标的映射表，否则返回 `nil`。
         * @throws 任务取消时抛出错误。
         */
        private static func authoredGlyphPositions(_ list: [Substring], in range: Range<Int>, source: NSString,
                                                   typesetter: SVGShaper, em: CGFloat) throws -> [Int: CGFloat]? {
            let coordinates = list.compactMap { Double($0) }
            guard coordinates.count == list.count, coordinates.allSatisfy(\.isFinite) else { return nil }
            let line: NativeLine? = typesetter.native(range)
            let clusters = try typesetter.clusters(line, in: range, string: source, measureAdvance: false, vertical: false)
            guard clusters.count == coordinates.count,
                  let first = clusters.first, first.range.lowerBound == range.lowerBound else { return nil }
            var confirmsLigature = false
            var positions: [Int: CGFloat] = [:]
            let tolerance = max(0.015, em * 0.025)
            var authoredOrigin = coordinates[0]
            var shapedOrigin = first.bounds.minX
            var followsSpace = false
            for (index, cluster) in clusters.enumerated() {
                let coordinate = coordinates[index]
                if followsSpace {
                    // An export can bake justification into the absolute coordinates.
                    // Verify the glyph positions within each word against the shaped text.
                    guard coordinate >= coordinates[index - 1] else { return nil }
                    authoredOrigin = coordinate
                    shapedOrigin = cluster.bounds.minX
                }
                let authored = coordinate - authoredOrigin
                let shaped = cluster.bounds.minX - shapedOrigin
                guard cluster.hb?.glyphRange.count == 1 || (cluster.runs.count == 1 && cluster.runs[0].glyphs.count == 1),
                      abs(authored - shaped) <= tolerance else { return nil }
                if cluster.range.count > 1 {
                    let letters = source.substring(with: NSRange(cluster.range)).utf8
                    guard letters.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
                    // Require later glyph positions to corroborate the shared coordinate.
                    confirmsLigature = confirmsLigature || index + 2 < clusters.count
                }
                followsSpace = cluster.range.count == 1 && source.character(at: cluster.range.lowerBound) == 0x20
                positions[cluster.range.lowerBound] = coordinate
            }
            return confirmsLigature ? positions : nil
        }

        /**
         * @brief 将单条 `CTLine` 按组合字符序列边界切分为独立的 `PositionedText.Cluster` 列表，并构建竖排字形放置变换。
         *
         * @param line 已塑形的 `CTLine`。
         * @param range 该行涵盖的布局文本范围。
         * @param string 布局文本的 `NSString` 视图。
         * @param measureAdvance 是否为多字形簇通过光标偏移细化逻辑步进宽度。
         * @param vertical 是否为竖排模式（启用原生竖排与直立/侧躺字形放置矩阵）。
         * @return 按字符偏移升序排列的字素簇数组。
         * @throws 任务取消时抛出错误。
         */
        #if !EBOOK_HB_ONLY
        private static func shapedClusters(on line: CTLine, in range: Range<Int>, string: NSString,
                                           measureAdvance: Bool, vertical: Bool) throws
            -> [PositionedText.Cluster] {
            struct Shape {
                var bounds = CGRect.null
                var runs: [PositionedText.RunSlice] = []
                var nativeVertical = false
                var upright = false
                var verticalAdvance: CGFloat = 0

                mutating func append(_ run: CTRun, glyph: Int, bounds: CGRect,
                                     nativeVertical: Bool, upright: Bool, verticalAdvance: CGFloat) {
                    self.bounds = self.bounds.union(bounds)
                    self.nativeVertical = self.nativeVertical || nativeVertical
                    self.upright = self.upright || upright
                    self.verticalAdvance = max(self.verticalAdvance, verticalAdvance)
                    if let last = runs.last, last.run === run, last.glyphs.upperBound == glyph {
                        runs[runs.count - 1].glyphs = last.glyphs.lowerBound..<(glyph + 1)
                    } else {
                        runs.append(.init(run: run, glyphs: glyph..<(glyph + 1)))
                    }
                }
            }
            var shapes: [Int: Shape] = [:]
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let count = CTRunGetGlyphCount(run)
                guard count > 0 else { continue }
                let attributes = CTRunGetAttributes(run) as NSDictionary
                let native = vertical && (attributes[TextAttribute.verticalForms] as? Bool == true)
                let upright = vertical && (attributes[EBookTypography.svgUprightGlyph.rawValue] as? Bool == true)
                var indices = [CFIndex](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                var advances = [CGSize](repeating: .zero, count: count)
                CTRunGetStringIndices(run, CFRange(), &indices)
                CTRunGetPositions(run, CFRange(), &positions)
                CTRunGetAdvances(run, CFRange(), &advances)
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                CTRunGetTypographicBounds(run, CFRange(), &ascent, &descent, nil)
                let font = attributes[TextAttribute.font] as! CTFont
                let em = CTFontGetSize(font)
                var verticalAdvances: [CGSize] = []
                var verticalTranslations: [CGSize] = []
                if native {
                    var glyphs = [CGGlyph](repeating: 0, count: count)
                    verticalAdvances = [CGSize](repeating: .zero, count: count)
                    verticalTranslations = [CGSize](repeating: .zero, count: count)
                    CTRunGetGlyphs(run, CFRange(), &glyphs)
                    CTFontGetAdvancesForGlyphs(font, .vertical, &glyphs, &verticalAdvances, count)
                    CTFontGetVerticalTranslationsForGlyphs(font, &glyphs, &verticalTranslations, count)
                }
                for glyph in 0..<count where range.contains(indices[glyph]) {
                    if glyph.isMultiple(of: 256) { try Task.checkCancellation() }
                    let offset = max(range.lowerBound, string.rangeOfComposedCharacterSequence(at: indices[glyph]).location)
                    let position = positions[glyph]
                    let advance = advances[glyph].width
                    guard position.x.isFinite, position.y.isFinite, advance.isFinite else { continue }
                    // Undo the font's vertical glyph offset to recover the shaped inline origin.
                    let start = native ? verticalTranslations[glyph].height - position.y : position.x
                    let top = native ? -em / 2 : -position.y - ascent
                    let height = native ? em : ascent + descent
                    let bounds = CGRect(x: min(start, start + advance), y: top, width: abs(advance), height: height)
                    let nativeAdvance = native ? abs(verticalAdvances[glyph].height) : 0
                    let inlineAdvance = nativeAdvance > 0 ? nativeAdvance : (native || upright ? em : 0)
                    shapes[offset, default: .init()].append(run, glyph: glyph, bounds: bounds,
                        nativeVertical: native, upright: upright, verticalAdvance: inlineAdvance)
                }
            }
            let starts = shapes.keys.sorted()
            return starts.enumerated().map { index, start in
                let end = index + 1 < starts.count ? starts[index + 1] : range.upperBound
                let shape = shapes[start]!
                var bounds = shape.bounds
                if measureAdvance, !shape.nativeVertical, shape.runs.reduce(0, { $0 + $1.glyphs.count }) > 1 {
                    // A mark can sit outside the character's advance even though it uses the same cell.
                    func caret(_ offset: Int) -> CGFloat {
                        var secondary: CGFloat = 0
                        let primary = CTLineGetOffsetForStringIndex(line, offset, &secondary)
                        let a = min(max(primary, bounds.minX), bounds.maxX)
                        let b = min(max(secondary, bounds.minX), bounds.maxX)
                        return abs(primary - a) <= abs(secondary - b) ? a : b
                    }
                    let a = caret(start)
                    let b = caret(end)
                    if a != b {
                        bounds.origin.x = min(a, b)
                        bounds.size.width = abs(b - a)
                    }
                }
                guard vertical else { return .init(range: start..<end, bounds: bounds, runs: shape.runs) }
                let flip = CGAffineTransform(scaleX: 1, y: -1)
                let turn = CGAffineTransform(rotationAngle: -.pi / 2)
                let scale = bounds.width > 0 && shape.verticalAdvance > 0 ? shape.verticalAdvance / bounds.width : 1
                let center = bounds.midX
                let placement: CGAffineTransform
                if shape.nativeVertical {
                    placement = flip.concatenating(turn)
                } else if shape.upright {
                    placement = flip.concatenating(.init(translationX: -center, y: -bounds.midY))
                        .concatenating(turn).concatenating(.init(translationX: center, y: 0))
                } else {
                    placement = flip.concatenating(.init(translationX: 0, y: -bounds.midY))
                }
                let correction = CGAffineTransform(translationX: center, y: 0).scaledBy(x: 1 / scale, y: 1)
                    .translatedBy(x: -center, y: 0)
                let cross = shape.upright ? max(shape.verticalAdvance, bounds.width) : bounds.height
                bounds.origin.y = -cross / 2
                bounds.size.height = cross
                return .init(range: start..<end, bounds: bounds, runs: shape.runs,
                             glyphPlacement: .init(transform: placement.concatenating(correction), nativeVertical: shape.nativeVertical),
                             advanceScale: scale)
            }
        }
        #endif
    }

    /**
     * @brief 为 SVG 矢量形状构建包含填充、描边、抗锯齿与绘制顺序的 `Vector` 对象，以及对应的指针命中区域。
     *
     * @param path 局部坐标系下的矢量路径。
     * @param style 元素的合并 SVG 样式表。
     * @param transform 局部空间到页面空间的仿射变换。
     * @param viewport 当前 SVG 视口尺寸。
     * @param visible 元素当前可见性状态。
     * @param events 解析后的 `pointer-events` 策略。
     * @param source 按属性名（`"fill"`/`"stroke"`）、墨迹边界和不透明度解析颜料源的回调。
     * @return 生成的 `Vector` 绘制描述与 `PointerRegion` 命中区域。
     * @throws 颜料解析失败或任务取消时抛出错误。
     */
    private static func svgVector(_ path: CGPath, style: [String: String], transform: CGAffineTransform,
                                  viewport: CGSize, visible: Bool, events: SVGPointerEvents,
                                  source: (String, CGRect, CGFloat) throws -> Vector.Paint.Source?) throws -> (Vector, PointerRegion) {
        var map = transform
        let antialiasesEdges: Bool? = switch style["shape-rendering"]?.lowercased() {
        case "crispedges", "optimizespeed": false
        case "geometricprecision": true
        default: nil
        }
        func paint(_ key: String, outline: CGPath, inHostSpace: Bool = false) throws -> Vector.Paint? {
            let opacity = svgOpacity(style["\(key)-opacity"], inheriting: 1) ?? 1
            let ink = inHostSpace ? EBookSVGClips.map(outline, through: transform.inverted()).boundingBoxOfPath
                : outline.boundingBoxOfPath
            let mapped = inHostSpace ? outline : outline.copy(using: &map)
            guard let mapped, !mapped.isEmpty, let paint = try source(key, ink, opacity) else { return nil }
            return Vector.Paint(path: mapped, source: paint, antialiasesEdges: antialiasesEdges)
        }
        let acceptsPointer = events.admits(visible: visible)
        let includesUnpaintedStroke = acceptsPointer && !events.requiresPaint && events.includesStroke && events != .boundingBox
        let outline = strokeOutline(path, style: style, transform: transform, viewport: viewport,
                                    includeUnpainted: includesUnpaintedStroke)
        let filled = try paint("fill", outline: path)
        let stroked = try outline.flatMap { try paint("stroke", outline: $0.path, inHostSpace: $0.inHostSpace) }
        let rule: CGPathFillRule = style["fill-rule"] == "evenodd" ? .evenOdd : .winding
        let region: PointerRegion
        if !acceptsPointer {
            region = .excluded
        } else if events == .boundingBox {
            region = .paths(fill: CGPath(rect: path.boundingBoxOfPath, transform: &map), rule: .winding)
        } else if events.requiresPaint {
            region = .paths(fill: filled?.path, rule: rule, stroke: stroked?.path)
        } else {
            let fill = events.includesFill ? filled?.path ?? path.copy(using: &map) : nil
            let stroke = events.includesStroke ? stroked?.path ?? outline.flatMap {
                $0.inHostSpace ? $0.path : $0.path.copy(using: &map)
            } : nil
            region = .paths(fill: fill, rule: rule, stroke: stroke)
        }
        func drawing(_ paint: Vector.Paint?) -> Vector.Paint? {
            if case .empty = paint?.source { return nil }
            return paint
        }
        let order = style["paint-order"].flatMap(Vector.PaintOperation.order) ?? Vector.PaintOperation.allCases
        return (Vector(fill: drawing(filled), stroke: drawing(stroked), fillRule: rule, order: order), region)
    }

    /**
     * @brief 根据线宽、线帽、连接样式、虚线模式与 `non-scaling-stroke` 将矢量路径扩展为可填充的描边轮廓路径。
     *
     * @param path 局部坐标系下的中心线路径。
     * @param style 元素样式字典。
     * @param transform 局部空间到宿主页面空间的仿射变换。
     * @param viewport 当前 SVG 视口尺寸。
     * @param em 当前字体字号，默认为 `16`。
     * @param includeUnpainted 当 `stroke="none"` 时是否仍生成描边轮廓（用于 `pointer-events: stroke/all` 命中测试）。
     * @param includesDashPattern 是否应用 `stroke-dasharray`/`stroke-dashoffset`，默认为 `true`。
     * @return 生成的描边轮廓路径及该路径是否已位于宿主页面空间的标志；无需描边或变换奇异时返回 `nil`。
     */
    private static func strokeOutline(_ path: CGPath, style: [String: String], transform: CGAffineTransform,
                                      viewport: CGSize, em: CGFloat = 16,
                                      includeUnpainted: Bool = false, includesDashPattern: Bool = true) -> (path: CGPath, inHostSpace: Bool)? {
        let width = strokeWidth(style, viewport: viewport, em: em)
        guard width > 0, includeUnpainted || style["stroke"].map({ $0 != "none" }) == true else { return nil }
        let cap: CGLineCap = switch style["stroke-linecap"] {
        case "round": .round
        case "square": .square
        default: .butt
        }
        let join: CGLineJoin = switch style["stroke-linejoin"] {
        case "round": .round
        case "bevel": .bevel
        default: .miter
        }
        let limit = length(style["stroke-miterlimit"]).flatMap { $0 >= 1 ? $0 : nil } ?? 4
        let nonScaling = style["vector-effect"] == "non-scaling-stroke"
        let determinant = transform.a * transform.d - transform.b * transform.c
        guard !nonScaling || (determinant.isFinite && determinant != 0) else { return nil }
        // A non-scaling outline is measured in the host viewport while paint stays in user coordinates.
        let centerline = nonScaling ? EBookSVGClips.map(path, through: transform) : path
        let diagonal = hypot(viewport.width, viewport.height) / sqrt(2)
        let dashed = includesDashPattern ? dashedSVGPath(centerline, style: style, diagonal: diagonal, em: em) : centerline
        let outline = dashed.copy(strokingWithWidth: width, lineCap: cap, lineJoin: join, miterLimit: limit)
        return (outline, nonScaling)
    }

    /**
     * @brief 解析元素的 `stroke-width` 属性值，百分比相对于视口归一化对角线计算，默认返回 `1`。
     *
     * @param style 元素样式字典。
     * @param viewport 当前 SVG 视口尺寸。
     * @param em 当前字体字号，默认为 `16`。
     * @return 非负描边线宽。
     */
    private static func strokeWidth(_ style: [String: String], viewport: CGSize, em: CGFloat = 16) -> CGFloat {
        let diagonal = hypot(viewport.width, viewport.height) / sqrt(2)
        return strokeLength(style["stroke-width"], relative: diagonal, em: em, nonnegative: true) ?? 1
    }

    /**
     * @brief 解析描边相关的长度属性（支持简单标量、长度表达式及无单位数表达式）。
     *
     * @param value 属性原始字符串。
     * @param relative 百分比参考基准（通常为视口归一化对角线）。
     * @param em 当前字体字号。
     * @param nonnegative 是否限制结果必须非负，默认为 `false`。
     * @return 解析后的有限长度值（绝对值不超过 `32768`）；无效时返回 `nil`。
     */
    private static func strokeLength(_ value: String?, relative: CGFloat, em: CGFloat, nonnegative: Bool = false) -> CGFloat? {
        if let scalar = length(value, relative: relative, em: em) { return scalar }
        guard let value, let calculation = EBookCSSMeasurement(value, nonnegative: nonnegative)
            ?? EBookCSSMeasurement(value, dimension: .number, nonnegative: nonnegative) else { return nil }
        let result = calculation.resolve(relative: relative, em: em)
        return abs(result) <= 32_768 ? result : nil
    }

    /**
     * @brief 按 `stroke-dasharray`、`stroke-dashoffset` 与 `pathLength` 将中心线路径切分为虚线路径。
     *
     * @param path 原始中心线路径。
     * @param style 元素样式字典。
     * @param diagonal 视口归一化对角线长度（供百分比虚线长度使用）。
     * @param em 当前字体字号。
     * @return 虚线化后的 `CGPath`；未设置虚线、参数无效或段数超过安全阈值时返回原路径。
     */
    private static func dashedSVGPath(_ path: CGPath, style: [String: String], diagonal: CGFloat, em: CGFloat) -> CGPath {
        guard let value = style["stroke-dasharray"], value.lowercased() != "none" else { return path }
        let tokens = EBookCSS.components(value[...], separatedBy: ",").flatMap(EBookCSS.words(in:))
        guard !tokens.isEmpty else { return path }
        var pattern = tokens.compactMap {
            strokeLength(String($0), relative: diagonal, em: em, nonnegative: true)
        }
        guard pattern.count == tokens.count, pattern.allSatisfy({ $0 >= 0 }),
              let metric = TextPath(path: path, startOffset: nil, authorLength: nil, em: 16, reversed: false) else {
            return path
        }
        let authorLength = length(style["pathLength"] ?? style["pathlength"])
        let scale = authorLength.flatMap { $0 > 0 ? metric.length / $0 : nil } ?? 1
        if !pattern.count.isMultiple(of: 2) { pattern += pattern }
        pattern = pattern.map { $0 * scale }
        let period = pattern.reduce(0, +)
        guard period.isFinite, period > 0,
              metric.length / period * CGFloat(pattern.count) <= 131_072 else { return path }
        let offset = (strokeLength(style["stroke-dashoffset"], relative: diagonal, em: em) ?? 0) * scale
        let phase = offset.isFinite ? offset.truncatingRemainder(dividingBy: period) : 0
        return path.copy(dashingWithPhase: phase < 0 ? phase + period : phase, lengths: pattern)
    }

    /**
     * @brief 将基础 SVG 形状元素（`rect`、`circle`、`ellipse`、`line`、`polyline`、`polygon`、`path`）转换为局部 `CGPath`，并可选记录标记顶点。
     *
     * @param element 目标 SVG 形状元素。
     * @param viewport 当前 SVG 视口尺寸（用于解析百分比几何属性）。
     * @param attributes 可选的覆盖属性字典（通常为合并 CSS 后的样式表）；为 `nil` 时读取 `element.attributes`。
     * @param markers 可选的标记路径收集器，用于记录起止与中间顶点切线方向。
     * @return 生成的矢量路径；元素不是受支持的基本形状或路径数据无效时返回 `nil`。
     */
    static func svgShape(_ element: EBookChapter.Element, viewport: CGSize,
                         attributes: [String: String]? = nil, markers: EBookSVGMarkers.Path? = nil) -> CGPath? {
        let attributes = attributes ?? element.attributes
        func x(_ key: String) -> CGFloat { svgGeometryLength(attributes[key], relative: viewport.width) ?? 0 }
        func y(_ key: String) -> CGFloat { svgGeometryLength(attributes[key], relative: viewport.height) ?? 0 }
        let origin = CGPoint(x: x("x"), y: y("y"))
        let size = CGSize(width: max(0, x("width")), height: max(0, y("height")))
        let rect = CGRect(origin: origin, size: size)
        func radii() -> (x: CGFloat, y: CGFloat) {
            let rx = svgGeometryLength(attributes["rx"], relative: viewport.width).flatMap { $0 >= 0 ? $0 : nil }
            let ry = svgGeometryLength(attributes["ry"], relative: viewport.height).flatMap { $0 >= 0 ? $0 : nil }
            return (rx ?? ry ?? 0, ry ?? rx ?? 0)
        }
        let vector: CGPath?
        switch element.name {
        case "rect":
            guard !rect.isEmpty else { return CGMutablePath() }
            let radius = radii()
            let rx = min(rect.width / 2, radius.x)
            let ry = min(rect.height / 2, radius.y)
            markers?.rectangle(rect, rx: rx, ry: ry)
            if rx == 0 || ry == 0 {
                vector = CGPath(rect: rect, transform: nil)
            } else {
                vector = CGPath(roundedRect: rect, cornerWidth: rx, cornerHeight: ry, transform: nil)
            }
        case "circle", "ellipse":
            let radius = svgGeometryLength(attributes["r"], relative: hypot(viewport.width, viewport.height) / sqrt(2)) ?? 0
            let resolvedRadii = element.name == "circle" ? (x: radius, y: radius) : radii()
            guard resolvedRadii.x > 0, resolvedRadii.y > 0 else { return CGMutablePath() }
            let ellipse = CGRect(x: x("cx") - resolvedRadii.x, y: y("cy") - resolvedRadii.y,
                                 width: 2 * resolvedRadii.x, height: 2 * resolvedRadii.y)
            markers?.ellipse(ellipse)
            vector = CGPath(ellipseIn: ellipse, transform: nil)
        case "line", "polyline", "polygon":
            let points = element.name == "line" ? [x("x1"), y("y1"), x("x2"), y("y2")] : numbers(attributes["points"] ?? "")
            let shape = CGMutablePath()
            if points.count >= 4, points.count.isMultiple(of: 2) {
                let first = CGPoint(x: points[0], y: points[1])
                shape.move(to: first)
                markers?.move(to: first)
                for index in stride(from: 2, to: points.count, by: 2) {
                    let point = CGPoint(x: points[index], y: points[index + 1])
                    shape.addLine(to: point)
                    markers?.line(to: point)
                }
                if element.name == "polygon" {
                    shape.closeSubpath()
                    markers?.close()
                }
            }
            vector = shape
        case "path": vector = svgPath(attributes["d"] ?? "", markers: markers)
        default: vector = nil
        }

        return vector
    }

    /**
     * @brief CSS/SVG `transform-box` 参考框类型枚举。
     */
    private enum SVGTransformBox {
        /// @brief 以当前 SVG 视口（`view-box`）或外层布局框作为参考框。
        case viewport
        /// @brief 以对象填充边界框（`fill-box`）作为参考框。
        case fill
        /// @brief 以包含描边的对象边界框（`stroke-box`）作为参考框。
        case stroke

        /**
         * @brief 将 CSS `transform-box` 字符串解析为枚举值。
         *
         * @param value 属性原始字符串。
         * @param hasLayoutBox 当前元素是否拥有 CSS 布局盒（如根 `<svg>` 宿主）。
         */
        init?(_ value: String?, hasLayoutBox: Bool) {
            switch value?.lowercased() {
            case nil, "view-box", "initial", "unset", "revert", "revert-layer": self = .viewport
            case "content-box" where hasLayoutBox, "border-box" where hasLayoutBox: self = .viewport
            case "fill-box", "content-box": self = .fill
            case "stroke-box", "border-box": self = .stroke
            default: return nil
            }
        }
    }

    /**
     * @brief 若样式同时启用了非空变换且 `transform-box` 依赖对象自身几何（`fill`/`stroke`），则返回对应的参考框模式。
     *
     * @param style 元素合并后的 SVG 样式表。
     * @return 依赖对象几何时返回 `.fill` 或 `.stroke`，否则返回 `nil`。
     */
    private static func svgObjectTransformBox(_ style: [String: String]) -> SVGTransformBox? {
        guard transformValue(style) != nil,
              let box = SVGTransformBox(style["transform-box"], hasLayoutBox: false), box != .viewport else { return nil }
        return box
    }

    /**
     * @brief 在能力检测阶段校验 SVG 元素的 `transform`、`transform-origin` 与 `transform-box` 组合是否受支持。
     *
     * @param element 目标 SVG 元素。
     * @param style 元素合并后的 SVG 属性表。
     * @param outerViewport 是否为最外层根 `<svg>` 元素，默认为 `false`。
     * @param allowsContainerBox 是否允许容器元素（`<g>`、`<a>`、`<use>`）使用对象级 `transform-box`，默认为 `false`。
     * @return 变换属性语法合法且可求解时返回 `true`。
     */
    static func supportsSVGTransform(_ element: EBookChapter.Element, style: [String: String],
                                     outerViewport: Bool = false, allowsContainerBox: Bool = false) -> Bool {
        let viewport = CGRect(x: 0, y: 0, width: 100, height: 100)
        let frame = outerViewport ? viewport : nil
        let usesGeometry = element.name == "image" || EBookMarkup.svgTextRoots.contains(element.name)
            || (allowsContainerBox && (element.name == "use" || Composer.isTransformGroup(element)))
        return svgTransform(element, style: style, view: viewport, em: 16,
                            cssTransform: false, outerFrame: frame,
                            shape: element.name == "foreignobject" ? CGPath(rect: viewport, transform: nil) : nil,
                            referenceBox: usesGeometry ? viewport : nil,
                            pageViewport: viewport.size, checking: true) != nil
    }

    /**
     * @brief 解析 SVG `<foreignObject>` 元素的局部视口矩形（`x`、`y`、`width`、`height`）。
     *
     * @param style 元素样式属性字典。
     * @param viewport 父级 SVG 视口尺寸。
     * @param em 当前字体字号。
     * @return 宽高非负的局部视口矩形。
     */
    private static func foreignViewport(_ style: [String: String], viewport: CGSize, em: CGFloat) -> CGRect {
        CGRect(x: svgGeometryLength(style["x"], relative: viewport.width, em: em) ?? 0,
               y: svgGeometryLength(style["y"], relative: viewport.height, em: em) ?? 0,
               width: max(0, svgGeometryLength(style["width"], relative: viewport.width, em: em) ?? 0),
               height: max(0, svgGeometryLength(style["height"], relative: viewport.height, em: em) ?? 0))
    }

    /**
     * @brief 结合显式宽高属性与图像自然尺寸，解析 SVG `<image>` 元素的局部目标视口矩形。
     *
     * @param style `<image>` 元素的合并属性字典。
     * @param viewport 父级 SVG 视口尺寸。
     * @param natural 可选的图像自然尺寸（在仅指定单边或均未指定时用于按宽高比推算）。
     * @return 有效的非空视口矩形；宽高非正或非有限时返回 `nil`。
     */
    private static func svgImageViewport(_ style: [String: String], viewport: CGSize, natural: CGSize?) -> CGRect? {
        let width = svgGeometryLength(style["width"], relative: viewport.width)
        let height = svgGeometryLength(style["height"], relative: viewport.height)
        var size = CGSize(width: width ?? 0, height: height ?? 0)
        if let natural, natural.width > 0, natural.height > 0 {
            size.width = width ?? height.map { $0 * natural.width / natural.height } ?? natural.width
            size.height = height ?? width.map { $0 * natural.height / natural.width } ?? natural.height
        }
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        return CGRect(x: svgGeometryLength(style["x"], relative: viewport.width) ?? 0,
                      y: svgGeometryLength(style["y"], relative: viewport.height) ?? 0,
                      width: size.width, height: size.height)
    }

    /**
     * @brief 提取样式字典中有效的 `transform` 属性字符串，过滤 `none` 与 CSS 全局重置关键字。
     *
     * @param style 样式声明字典。
     * @return 有效的变换表达式字符串；无变换时返回 `nil`。
     */
    private static func transformValue(_ style: [String: String]) -> String? {
        guard let transform = style["transform"],
              !["none", "initial", "unset", "revert", "revert-layer"].contains(transform.lowercased()) else { return nil }
        return transform
    }

    /**
     * @brief 计算 HTML 盒模型的 2D CSS 仿射变换矩阵，结合 `transform-box` 与默认居中原点解析 `transform-origin`。
     *
     * @param value 已过滤后的 CSS `transform` 属性值。
     * @param style 盒模型的完整样式声明字典。
     * @param border 盒的边框盒矩形。
     * @param content 盒的内容盒矩形。
     * @param em 当前字体字号。
     * @param viewport 页面视口尺寸。
     * @return 解析后的 2D 仿射变换矩阵；语法或参考框无效时返回 `nil`。
     */
    private static func htmlTransform(_ value: String, style: [String: String], border: CGRect, content: CGRect,
                                      em: CGFloat, viewport: CGSize) -> CGAffineTransform? {
        let reference: CGRect
        switch style["transform-box"]?.lowercased() {
        case "content-box", "fill-box": reference = content
        case nil, "border-box", "stroke-box", "view-box", "initial", "unset", "revert", "revert-layer": reference = border
        default: return nil
        }
        return transformMatrix(value, origin: style["transform-origin"], reference: reference,
                               defaultOrigin: CGPoint(x: reference.midX, y: reference.midY), em: em, pageViewport: viewport)
    }

    /**
     * @brief 计算 SVG 元素的局部 2D 仿射变换矩阵，按 SVG/CSS 规范解析 `transform-box` 与 `transform-origin`。
     *
     * @param element 目标 SVG 元素。
     * @param style 元素合并后的 SVG 属性表。
     * @param view 当前生效的 SVG `viewBox` 矩形。
     * @param em 当前字体字号。
     * @param cssTransform 变换是否来源于 CSS 声明（影响默认原点位于参考框左上角/中心或坐标原点）。
     * @param outerFrame 若为根 `<svg>` 宿主，传入其在页面中的布局边框矩形。
     * @param shape 可选的预构建局部路径（避免重复解析基本形状）。
     * @param referenceBox 可选的预先测量好的对象参考框（用于容器、文本或图像）。
     * @param pageViewport 可选的页面根视口尺寸（支持 `vw`/`vh` 单位）。
     * @param checking 是否处于能力检查模式（跳过真实几何求值）。
     * @return 计算出的仿射变换矩阵；无变换返回 `.identity`，语法无效返回 `nil`。
     */
    static func svgTransform(_ element: EBookChapter.Element, style: [String: String], view: CGRect,
                             em: CGFloat, cssTransform: Bool, outerFrame: CGRect? = nil, shape: CGPath? = nil,
                             referenceBox: CGRect? = nil, pageViewport: CGSize? = nil, checking: Bool = false) -> CGAffineTransform? {
        guard let value = transformValue(style) else { return .identity }
        guard let box = SVGTransformBox(style["transform-box"], hasLayoutBox: outerFrame != nil) else { return nil }
        let reference: CGRect
        switch box {
        case .viewport:
            reference = outerFrame ?? view
        case .fill, .stroke:
            if let referenceBox {
                reference = referenceBox
                break
            }
            guard svgShapeNames.contains(element.name) || shape != nil else { return nil }
            if checking {
                reference = view
            } else {
                guard let outline = shape ?? svgShape(element, viewport: view.size, attributes: style) else { return nil }
                let fill = outline.boundingBoxOfPath
                if box == .stroke, let stroke = strokeOutline(outline, style: style, transform: .identity, viewport: view.size,
                                                              em: em, includesDashPattern: false) {
                    reference = fill.union(stroke.path.boundingBoxOfPath)
                } else { reference = fill.isNull ? .zero : fill }
            }
        }
        let defaultOrigin: CGPoint
        if cssTransform, outerFrame != nil {
            defaultOrigin = CGPoint(x: reference.midX, y: reference.midY)
        } else if cssTransform || style["transform-box"] != nil {
            defaultOrigin = reference.origin
        } else {
            defaultOrigin = .zero
        }
        return transformMatrix(value, origin: style["transform-origin"], reference: reference, defaultOrigin: defaultOrigin,
                               em: em, pageViewport: pageViewport, defaultViewport: view.size)
    }

    /**
     * @brief 解析变换函数列表并绕 `transform-origin` 枢轴点共轭组合得到最终 2D 仿射变换矩阵。
     *
     * @param value 变换函数列表字符串。
     * @param origin 可选的 `transform-origin` 属性值。
     * @param reference 参考框矩形（用于百分比平移与原点偏移）。
     * @param defaultOrigin 未指定 `transform-origin` 时使用的默认枢轴点。
     * @param em 当前字体字号。
     * @param pageViewport 可选的页面视口尺寸。
     * @param defaultViewport 当 `pageViewport` 为 `nil` 时回退使用的默认视口尺寸。
     * @return 有限的 2D 仿射变换矩阵；语法无效或包含非零 Z 深度时返回 `nil`。
     */
    private static func transformMatrix(_ value: String, origin: String?, reference: CGRect, defaultOrigin: CGPoint,
                                        em: CGFloat, pageViewport: CGSize?, defaultViewport: CGSize? = nil) -> CGAffineTransform? {
        guard let matrix = affine(value, reference: reference.size, em: em, pageViewport: pageViewport) else { return nil }
        let pivot: CGPoint
        if let origin, !["initial", "unset", "revert", "revert-layer"].contains(origin.lowercased()) {
            var positions = EBookCSS.words(in: origin[...])
            if positions.count == 3 {
                let depth = positions.removeLast()
                guard !depth.contains("%"), let z = EBookCSSMeasurement(String(depth)),
                      z.resolve(relative: 0, em: em) == 0
                else { return nil }
            }
            guard (1...2).contains(positions.count),
                  let position = EBookMaskImage.Position.parse(positions.joined(separator: " "), forBasicShape: true)
            else { return nil }
            let viewport = pageViewport ?? defaultViewport ?? reference.size
            pivot = CGPoint(x: reference.minX + position.x.offset(freeSpace: reference.width, em: em, viewport: viewport),
                            y: reference.minY + position.y.offset(freeSpace: reference.height, em: em, viewport: viewport))
        } else {
            pivot = defaultOrigin
        }
        let transform = CGAffineTransform(translationX: -pivot.x, y: -pivot.y).concatenating(matrix)
            .concatenating(.init(translationX: pivot.x, y: pivot.y))
        return [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty].allSatisfy(\.isFinite)
            ? transform : nil
    }

    /**
     * @brief 以默认参考尺寸（`.zero`）和字号（`16`）解析无相对单位的 SVG/CSS 变换函数列表。
     *
     * @param source 变换函数列表字符串（如 `"translate(10, 20) rotate(45)"`）。
     * @return 组合后的 2D 仿射变换矩阵；语法不受支持或数值非有限时返回 `nil`。
     */
    static func affine(_ source: String) -> CGAffineTransform? {
        affine(source, reference: .zero, em: 16, pageViewport: nil)
    }

    /**
     * @brief 解析 CSS/SVG 2D 变换函数序列（`matrix`、`translate*`、`scale*`、`rotate*`、`skew*`）并右乘组合。
     *
     * @param source 变换列表原始字符串（最大允许 16 KiB）。
     * @param reference 百分比平移与旋转中心所使用的参考尺寸。
     * @param em 当前字体字号。
     * @param pageViewport 可选的页面视口尺寸（用于解析视口单位）。
     * @return 组合后的有限仿射变换矩阵；存在未知函数、参数错误或非有限结果时返回 `nil`。
     */
    private static func affine(_ source: String, reference: CGSize, em: CGFloat, pageViewport: CGSize?) -> CGAffineTransform? {
        guard source.utf8.count <= 16_384 else { return nil }
        var result = CGAffineTransform.identity
        var rest = source.drop(while: { $0.isWhitespace || $0 == "," })
        func angle(_ value: Substring) -> CGFloat? {
            transformAngle(value) ?? EBookCSSMeasurement(String(value), dimension: .angle)?.resolve(relative: 0, em: em)
        }
        func distance(_ value: Substring, relative: CGFloat) -> CGFloat? {
            length(String(value), relative: relative, em: em)
                ?? EBookCSSMeasurement(String(value), allowsViewportUnits: pageViewport != nil)?
                    .resolve(relative: relative, em: em, viewport: pageViewport)
        }
        func number(_ value: Substring) -> CGFloat? {
            EBookCSSMeasurement.numberOrPercentage(String(value))
        }
        while !rest.isEmpty {
            guard let function = EBookCSS.filterFunction(in: rest) else { return nil }
            let name = function.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = EBookCSS.components(function.arguments, separatedBy: ",")
            let split = parts.map(EBookCSS.words)
            guard split.allSatisfy({ !$0.isEmpty }) else { return nil }
            let arguments = split.flatMap { $0 }
            let step: CGAffineTransform
            switch (name, arguments.count) {
            case ("matrix", 6):
                let values = arguments.compactMap(number)
                guard values.count == 6 else { return nil }
                step = .init(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
            case ("translate", 1...2), ("translatex", 1):
                guard let x = distance(arguments[0], relative: reference.width),
                      let y = arguments.count == 1 ? 0 : distance(arguments[1], relative: reference.height) else { return nil }
                step = .init(translationX: x, y: y)
            case ("translatey", 1):
                guard let y = distance(arguments[0], relative: reference.height) else { return nil }
                step = .init(translationX: 0, y: y)
            case ("translate3d", 3):
                guard !arguments[2].contains("%"), distance(arguments[2], relative: 0) == 0,
                      let x = distance(arguments[0], relative: reference.width),
                      let y = distance(arguments[1], relative: reference.height) else { return nil }
                step = .init(translationX: x, y: y)
            case ("scale", 1...2):
                guard let x = number(arguments[0]), let y = number(arguments[arguments.count - 1]) else { return nil }
                step = .init(scaleX: x, y: y)
            case ("scalex", 1), ("scaley", 1):
                guard let scale = number(arguments[0]) else { return nil }
                step = name == "scalex" ? .init(scaleX: scale, y: 1) : .init(scaleX: 1, y: scale)
            case ("rotate", 1), ("rotatez", 1):
                guard let value = angle(arguments[0]) else { return nil }
                step = .init(rotationAngle: value)
            case ("rotate", 3):
                guard let value = angle(arguments[0]), let x = distance(arguments[1], relative: reference.width),
                      let y = distance(arguments[2], relative: reference.height) else { return nil }
                step = CGAffineTransform(translationX: x, y: y).rotated(by: value).translatedBy(x: -x, y: -y)
            case ("skew", 1...2), ("skewx", 1):
                guard let x = angle(arguments[0]),
                      let y = arguments.count == 1 ? 0 : angle(arguments[1]) else { return nil }
                step = .init(a: 1, b: tan(y), c: tan(x), d: 1, tx: 0, ty: 0)
            case ("skewy", 1):
                guard let y = angle(arguments[0]) else { return nil }
                step = .init(a: 1, b: tan(y), c: 0, d: 1, tx: 0, ty: 0)
            default: return nil
            }
            result = step.concatenating(result)
            guard [result.a, result.b, result.c, result.d, result.tx, result.ty].allSatisfy(\.isFinite) else { return nil }
            rest = function.rest.drop(while: { $0.isWhitespace || $0 == "," })
        }
        return result
    }

    /**
     * @brief 检查 SVG 路径数据字符串的 UTF-8 字节大小是否在允许的安全上限（256 KiB）之内。
     *
     * @param source SVG `d` 属性字符串。
     * @return 字节数不超过 256 KiB 时返回 `true`。
     */
    static func supportsPathDataSize(_ source: String) -> Bool {
        source.utf8.count <= 256 * 1024
    }

    /**
     * @brief 以严格模式解析 CSS `path()` 路径数据字符串；遇到任何语法错误即返回 `nil`。
     *
     * @note CSS `path()` 要求完整合法的几何定义；而 SVG `<path d="...">` 在遇错时会保留此前已解析完成的路径段。
     *
     * @param source 路径命令字符串。
     * @return 完整解析成功的 `CGPath`；语法错误或超过大小限制时返回 `nil`。
     */
    static func path(_ source: String) -> CGPath? {
        parsePath(source, markers: nil, recover: false)
    }

    /**
     * @brief 以 SVG 容错恢复模式解析 `<path d="...">` 路径数据，并同步记录标记顶点信息。
     *
     * @param source SVG 路径数据字符串。
     * @param markers 可选的标记路径收集器。
     * @return 解析得到的 `CGPath`（遇到语法错误时截断保留此前完整段）；超出大小上限时返回 `nil`。
     */
    private static func svgPath(_ source: String, markers: EBookSVGMarkers.Path?) -> CGPath? {
        guard supportsPathDataSize(source), !Task.isCancelled else { return nil }
        if markers == nil, let path = try? EBookSVGReplay.path(source) { return path }
        // Marker tangents and partial recovery need the host's segment callback.
        return parsePath(source, markers: markers, recover: true)
    }

    /**
     * @brief 基于 UTF-8 字节流的轻量级 SVG 路径数据词法扫描器。
     */
    private struct PathDataScanner {
        /// @brief 路径字符串的 UTF-8 字节数组。
        let bytes: [UInt8]
        /// @brief 当前扫描游标下标。
        var index = 0

        /// @brief 当前游标处的字节；到达末尾时为 `nil`。
        var next: UInt8? { index < bytes.count ? bytes[index] : nil }

        /**
         * @brief 跳过当前游标处的 ASCII 空白字符（空格、制表符、换行与回车）。
         */
        mutating func skipWhitespace() {
            while let next, next == 32 || next == 9 || next == 10 || next == 13 { index += 1 }
        }

        /**
         * @brief 若当前字节等于指定目标字节则前移游标并返回 `true`，否则保持不动。
         *
         * @param byte 期望匹配的 ASCII 字节值。
         * @return 匹配并消费成功时返回 `true`。
         */
        mutating func consume(_ byte: UInt8) -> Bool {
            guard next == byte else { return false }
            index += 1
            return true
        }

        /**
         * @brief 消费单个 ASCII 字母作为 SVG 路径命令字符。
         *
         * @return 识别到的命令字符；当前字节不是字母时返回 `nil`。
         */
        mutating func command() -> Character? {
            guard let next, (65...90).contains(next) || (97...122).contains(next) else { return nil }
            index += 1
            return Character(UnicodeScalar(next))
        }

        /**
         * @brief 连续跳过尽可能多的 ASCII 数字字节。
         *
         * @return 至少跳过了一位数字时返回 `true`。
         */
        private mutating func skipDigits() -> Bool {
            let start = index
            while let next, (48...57).contains(next) { index += 1 }
            return index > start
        }

        /**
         * @brief 解析一个支持符号、小数点与科学计数法的 SVG 浮点数参数。
         *
         * @return 解析成功的有限 `CGFloat` 值；格式非法时返回 `nil`。
         */
        mutating func number() -> CGFloat? {
            let start = index
            _ = consume(43) || consume(45)
            var hasDigits = skipDigits()
            if consume(46) { hasDigits = skipDigits() || hasDigits }
            guard hasDigits else { return nil }
            if consume(69) || consume(101) {
                _ = consume(43) || consume(45)
                guard skipDigits() else { return nil }
            }
            guard let value = Double(String(decoding: bytes[start..<index], as: UTF8.self)), value.isFinite else { return nil }
            return CGFloat(value)
        }

        /**
         * @brief 解析 SVG 椭圆弧命令（`A`/`a`）中的单字符二进制标志位（`'0'` 或 `'1'`）。
         *
         * @return `0` 或 `1`；当前字节不是标志位时返回 `nil`。
         */
        mutating func flag() -> CGFloat? {
            if consume(48) { return 0 }
            if consume(49) { return 1 }
            return nil
        }
    }

    /**
     * @brief 解析完整 SVG 路径命令集（`M`/`L`/`H`/`V`/`C`/`S`/`Q`/`T`/`A`/`Z` 及其相对小写变体）为 `CGPath`。
     *
     * @param source 路径数据字符串。
     * @param markers 可选的标记路径收集器。
     * @param recover 遇语法错误时是否返回已成功构造的前缀路径（SVG 容错模式），为 `false` 时返回 `nil`。
     * @return 构造好的 `CGPath` 或在错误/超限时返回 `nil`。
     */
    private static func parsePath(_ source: String, markers: EBookSVGMarkers.Path?, recover: Bool) -> CGPath? {
        guard supportsPathDataSize(source) else { return nil }
        var scanner = PathDataScanner(bytes: Array(source.utf8))
        let path = CGMutablePath()
        func invalid() -> CGPath? { recover ? path : nil }
        scanner.skipWhitespace()
        guard let firstCommand = scanner.next, firstCommand == 77 || firstCommand == 109 else { return invalid() }
        var current = CGPoint.zero
        var first = CGPoint.zero
        var command: Character = "M"
        var lastControl: CGPoint?
        var previous = ""
        var values: [CGFloat] = []
        values.reserveCapacity(7)
        while scanner.next != nil {
            let explicit = scanner.command()
            if let explicit { command = explicit }
            let operation = command.uppercased()
            let relative = String(command) != operation
            if operation == "Z" {
                path.closeSubpath()
                markers?.close()
                current = first
                command = " "
                previous = operation
                lastControl = nil
                scanner.skipWhitespace()
                continue
            }
            let count: Int
            switch operation {
            case "M", "L", "T": count = 2
            case "H", "V": count = 1
            case "Q", "S": count = 4
            case "C": count = 6
            case "A": count = 7
            default: return invalid()
            }
            values.removeAll(keepingCapacity: true)
            for parameter in 0..<count {
                scanner.skipWhitespace()
                if (explicit == nil || parameter > 0), scanner.consume(44) { scanner.skipWhitespace() }
                if operation == "A", parameter == 3 || parameter == 4 {
                    // Arc flags occupy one digit and can be packed together with the next number.
                    guard let flag = scanner.flag() else { return invalid() }
                    values.append(flag)
                } else {
                    guard let value = scanner.number() else { return invalid() }
                    if operation == "A", parameter == 2 {
                        values.append(value.truncatingRemainder(dividingBy: 360) * .pi / 180)
                    } else {
                        guard abs(value) <= 32_768 else { return invalid() }
                        values.append(value)
                    }
                }
            }
            let base = relative ? current : .zero
            func point(_ i: Int) -> CGPoint { CGPoint(x: base.x + values[i], y: base.y + values[i + 1]) }
            func reflectedControl() -> CGPoint {
                guard let lastControl else { return current }
                return CGPoint(x: current.x * 2 - lastControl.x, y: current.y * 2 - lastControl.y)
            }
            switch operation {
            case "M":
                current = point(0)
                path.move(to: current)
                markers?.move(to: current)
                first = current
                command = relative ? "l" : "L"
            case "L":
                current = point(0)
                path.addLine(to: current)
                markers?.line(to: current)
            case "H":
                current.x = base.x + values[0]
                path.addLine(to: current)
                markers?.line(to: current)
            case "V":
                current.y = base.y + values[0]
                path.addLine(to: current)
                markers?.line(to: current)
            case "C", "S":
                let first = operation == "C" ? point(0) : (previous == "C" || previous == "S") ? reflectedControl() : current
                let second = point(count - 4)
                current = point(count - 2)
                path.addCurve(to: current, control1: first, control2: second)
                markers?.curve(to: current, controls: [first, second])
                lastControl = second
            case "Q", "T":
                let control = operation == "Q" ? point(0) : (previous == "Q" || previous == "T") ? reflectedControl() : current
                current = point(count - 2)
                path.addQuadCurve(to: current, control: control)
                markers?.curve(to: current, controls: [control])
                lastControl = control
            case "A":
                let end = point(5)
                guard appendArc(to: path, from: current, end: end, radii: CGSize(width: values[0], height: values[1]),
                                rotation: values[2], large: values[3] == 1, sweep: values[4] == 1, markers: markers) else { return invalid() }
                current = end
            default: return invalid()
            }
            previous = operation
            scanner.skipWhitespace()
        }
        return path
    }

    /**
     * @brief 将 SVG 椭圆弧端点参数转换为经仿射变换的 Core Graphics 圆弧段并追加到目标路径。
     *
     * 按 SVG 规范自动放大不足以连接起终点的半径，当任一半径为零时退化为直线段，
     * 并在提供 `markers` 时补充计算起终点切线方向角。
     *
     * @param path 待追加弧段的可变路径。
     * @param start 弧段起点坐标。
     * @param end 弧段终点坐标。
     * @param radii 椭圆在未旋转坐标系下的半轴长（`width` 为 `rx`，`height` 为 `ry`）。
     * @param rotation 椭圆 x 轴旋转角（弧度）。
     * @param large 大弧标志（`large-arc-flag`）。
     * @param sweep 顺时针扫描标志（`sweep-flag`）。
     * @param markers 可选的标记路径收集器。
     * @return 成功追加弧段（或起终点重合/退化直线）时返回 `true`；出现非有限数值时返回 `false`。
     */
    static func appendArc(to path: CGMutablePath, from start: CGPoint, end: CGPoint, radii: CGSize,
                          rotation: CGFloat, large: Bool, sweep: Bool, markers: EBookSVGMarkers.Path? = nil) -> Bool {
        if start == end { return true }
        var rx = abs(radii.width)
        var ry = abs(radii.height)
        if rx == 0 || ry == 0 {
            path.addLine(to: end)
            markers?.line(to: end)
            return true
        }
        let midpoint = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let local = CGPoint(x: start.x - midpoint.x, y: start.y - midpoint.y)
            .applying(CGAffineTransform(rotationAngle: -rotation))
        var x = local.x / rx
        var y = local.y / ry
        let scale = hypot(x, y)
        guard scale > 0, scale.isFinite else { return false }
        if scale > 1 {
            rx *= scale
            ry *= scale
            x /= scale
            y /= scale
        }
        let side: CGFloat = large == sweep ? -1 : 1
        let diagonal = min(1, scale)
        let distance = side * sqrt(max(0, 1 - diagonal * diagonal))
        let centerX = (y / diagonal) * distance
        let centerY = (-x / diagonal) * distance
        let center = CGPoint(x: centerX * rx, y: centerY * ry)
            .applying(CGAffineTransform(rotationAngle: rotation))
        guard rx.isFinite, ry.isFinite, center.x.isFinite, center.y.isFinite else { return false }
        let begin = atan2(y - centerY, x - centerX)
        let finish = atan2(-y - centerY, -x - centerX)
        var delta = finish - begin
        if sweep && delta < 0 { delta += 2 * .pi }
        if !sweep && delta > 0 { delta -= 2 * .pi }
        let ellipse = CGAffineTransform(translationX: midpoint.x + center.x, y: midpoint.y + center.y)
            .rotated(by: rotation).scaledBy(x: rx, y: ry)
        path.addRelativeArc(center: .zero, radius: 1, startAngle: begin, delta: delta, transform: ellipse)
        if let markers {
            func tangent(at angle: CGFloat) -> CGFloat {
                let rotationMap = CGAffineTransform(rotationAngle: rotation)
                let direction = sweep ? CGFloat(1) : -1
                let point = CGPoint(x: -rx * sin(angle) * direction, y: ry * cos(angle) * direction).applying(rotationMap)
                return atan2(point.y, point.x)
            }
            markers.append(to: end, outgoing: tangent(at: begin), incoming: tangent(at: finish))
        }
        return true
    }
}
