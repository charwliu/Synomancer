import struct GraphicsCore.RGBColor
import struct GraphicsCore.Point2D
import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Affine2D
/**
 * @file EBookSVGMasks.swift
 * @brief 实现 SVG 与 CSS 遮罩的解析、瓦片平铺计算以及基于位图覆盖率的合成裁剪。
 */

import PublicationCore
import EBookStyles
import CoreGraphics
import Foundation

/**
 * @brief 表示可应用于绘制上下文的多层 SVG/CSS 遮罩。
 *
 * 负责将多个遮罩层按指定合成模式光栅化为单通道灰度覆盖率位图，
 * 并在像素预算约束下裁剪目标 `CGContext`。
 */
struct EBookSVGMask {
    /**
     * @brief 遮罩像素覆盖率的提取模式。
     */
    enum Mode: String {
        /// @brief 直接使用像素的 Alpha 通道作为遮罩覆盖率。
        case alpha
        /// @brief 按像素亮度（乘以 Alpha）计算遮罩覆盖率。
        case luminance
    }

    /**
     * @brief 多层遮罩之间的布尔合成操作符（对应 CSS `mask-composite`）。
     */
    enum Composite: String {
        /// @brief 源覆盖在目标之上（Porter-Duff source-over）。
        case add
        /// @brief 从源中减去目标区域（source-out）。
        case subtract
        /// @brief 取源与目标的交集（source-in）。
        case intersect
        /// @brief 取源与目标的对称差（xor）。
        case exclude

        /**
         * @brief 计算单个像素在当前合成模式下的合并覆盖率。
         *
         * @param source 当前遮罩层的 8 位覆盖率值（0...255）。
         * @param destination 下层已累积的 8 位覆盖率值（0...255）。
         * @return 合成后的 8 位覆盖率值（0...255）。
         */
        func coverage(source: UInt8, destination: UInt8) -> UInt8 {
            let source = Int(source)
            let destination = Int(destination)
            let numerator = switch self {
            case .add: 255 * source + (255 - source) * destination
            case .subtract: source * (255 - destination)
            case .intersect: source * destination
            case .exclude: source * (255 - destination) + (255 - source) * destination
            }
            return UInt8((numerator + 127) / 255)
        }

        /**
         * @brief 计算两个遮罩层边界矩形在当前合成模式下的有效包围盒。
         *
         * @param source 当前遮罩层的边界矩形。
         * @param destination 下层已累积的边界矩形。
         * @return 合成后的有效边界矩形。
         */
        func bounds(source: Rect2D, destination: Rect2D) -> Rect2D {
            switch self {
            case .add, .exclude: source.union(destination)
            case .subtract: source
            case .intersect: source.intersection(destination)
            }
        }
    }

    /**
     * @brief 单个遮罩层的绘制内容、裁剪区域及覆盖率转换配置。
     */
    struct Content {
        /**
         * @brief 遮罩层承载的底层图形来源。
         */
        enum Artwork {
            /// @brief 由 SVG `<mask>` 元素展开的矢量图层集合。
            case svg([EBookFixedPage.Layer])
            /// @brief 按平铺规则绘制的位图或外部 SVG 图像引用。
            case image(EBookMaskImage.Tiles, EBookReference)
            /// @brief 按平铺规则绘制的 CSS 渐变及其 `currentColor` 与字体字号。
            case gradient(EBookMaskImage.Tiles, EBookCSSGradient, RGBColor, em: Double)
        }

        /// @brief 遮罩在页面坐标系下的有效裁剪路径。
        let region: BookPath
        /// @brief 将遮罩像素转换为覆盖率时采用的模式（Alpha 或亮度）。
        let mode: Mode
        /// @brief 亮度模式下是否先将 sRGB 通道反伽马解码至线性 RGB 空间。
        let linearLuminance: Bool
        /// @brief 遮罩层的实际绘制内容。
        let artwork: Artwork

        /// @brief 当前遮罩内容在页面坐标系下的外接矩形；若 SVG 图层为空则返回 `.null`。
        var bounds: Rect2D {
            if case .svg(let layers) = artwork, layers.isEmpty { return .null }
            return region.boundingBoxOfPath
        }
    }

    /**
     * @brief 遮罩堆叠中的单个图层及其与下层的合成操作。
     */
    struct MaskLayer {
        /// @brief 当前层的遮罩内容；对应 `mask-image: none` 或无效引用时为 `nil`。
        let content: Content?
        /// @brief 当前层与下方已合成结果之间的合成模式。
        let composite: Composite
    }

    /// @brief 按 CSS 声明顺序（由顶到底）排列的遮罩图层列表。
    private let sources: [MaskLayer]
    /// @brief 遮罩嵌套的最大深度，用于限制递归光栅化的并发内存预算。
    let depth: Int
    /// @brief 绘制整个遮罩树所需的总光栅化遍数。
    private let rasterPasses: Int
    /// @brief 所有遮罩层合成后的总有效边界矩形。
    let bounds: Rect2D

    /**
     * @brief 使用给定遮罩图层列表构造遮罩对象，并预先汇总嵌套深度、光栅化遍数与总边界。
     *
     * @param sources 按 CSS 声明顺序排列的遮罩图层列表。
     */
    init(sources: [MaskLayer]) {
        self.sources = sources
        var depth = 1
        var rasterPasses = 0
        var bounds: Rect2D = .null
        for (index, source) in sources.reversed().enumerated() {
            let content = source.content?.bounds ?? .null
            bounds = index == 0 ? content : source.composite.bounds(source: content, destination: bounds)
            guard let artwork = source.content?.artwork, !content.isEmpty else { continue }
            rasterPasses += 1
            if case .svg(let layers) = artwork {
                for nested in layers.lazy.flatMap(\.groupsStarting).compactMap(\.mask) {
                    depth = max(depth, nested.depth + 1)
                    rasterPasses += nested.rasterPasses
                }
            }
        }
        self.depth = depth
        self.rasterPasses = rasterPasses
        self.bounds = bounds
    }

    /**
     * @brief 将当前多层遮罩光栅化为灰度掩码并应用到目标图形上下文。
     *
     * 所有遮罩层共享同一光栅网格与临时位图，按从底到顶的顺序累积单通道覆盖率，
     * 最终通过 `CGContext.clip(to:mask:)` 裁切上下文。
     *
     * @param context 待应用遮罩的目标 Core Graphics 上下文。
     * @param source 被遮罩元素在页面坐标系下的可见边界矩形。
     * @param pixelLimit 可选的外部像素数上限；为 `nil` 时按嵌套深度和遍数自动计算预算。
     * @param drawSVG 绘制 SVG 遮罩图层的回调，参数依次为图层列表、位图上下文、缩放倍率与像素预算。
     * @param drawImage 绘制位图或外部图像遮罩的回调，参数依次为资源引用、目标矩形、位图上下文与解码尺寸。
     * @return 成功应用遮罩时返回 `true`；若有效交集为空或无法分配位图则返回 `false`。
     */
    func apply(in context: CGContext, within source: Rect2D, pixelLimit: Int?,
               drawSVG: ([EBookFixedPage.Layer], CGContext, Double, Int) -> Void,
               drawImage: (EBookReference, Rect2D, CGContext, Double) -> Void) -> Bool {
        let rect = source.intersection(bounds).intersection(context.bookClip)
        guard !rect.isEmpty, rect.width.isFinite, rect.height.isFinite else { return false }
        let transform = context.bookDevice
        let targetWidth = max(1, rect.width * hypot(transform.a, transform.b))
        let targetHeight = max(1, rect.height * hypot(transform.c, transform.d))
        guard targetWidth.isFinite, targetHeight.isFinite else { return false }
        // Composite each source in the same raster grid and reuse one bitmap for all layers.
        // Bound concurrent storage by depth and total pixel work by the number of passes.
        let limit = pixelLimit ?? max(1, min(4_194_304, 10_000_000 / depth, 16_777_216 / max(1, rasterPasses)))
        let scale = min(1, 4096 / targetWidth, 4096 / targetHeight,
                        sqrt(Double(limit) / targetWidth / targetHeight))
        let width = max(1, Int((targetWidth * scale).rounded(.down)))
        let height = max(1, Int((targetHeight * scale).rounded(.down)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                         | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        var coverage = Data(count: width * height)
        let single = sources.count == 1
        for (index, source) in sources.reversed().enumerated() {
            let composite = index == 0 ? Composite.add : source.composite
            guard let content = source.content, content.bounds.intersects(rect) else {
                if composite == .subtract || composite == .intersect {
                    coverage.resetBytes(in: 0..<coverage.count)
                }
                continue
            }
            bitmap.saveGState()
            bitmap.clear(Rect2D(x: 0, y: 0, width: Double(width), height: Double(height)))
            bitmap.translateBy(x: 0, y: Double(height))
            bitmap.scaleBy(x: Double(width) / rect.width, y: -Double(height) / rect.height)
            bitmap.translateBy(x: -rect.minX, y: -rect.minY)
            if !single {
                bitmap.addPath(content.region)
                bitmap.clip()
            }
            let scale = max(Double(width) / rect.width, Double(height) / rect.height)
            switch content.artwork {
            case .svg(let layers):
                drawSVG(layers, bitmap, scale, limit)
            case .image(let tiles, let reference):
                tiles.draw(in: bitmap, limit: limit) { tile, canvas, decodeSize in
                    drawImage(reference, tile, canvas, decodeSize)
                }
            case let .gradient(tiles, gradient, color, em):
                tiles.draw(in: bitmap, limit: limit) { tile, canvas, _ in
                    gradient.draw(in: canvas, rect: tile, em: em, currentColor: color, pixelLimit: limit)
                }
            }
            bitmap.restoreGState()
            coverage.withUnsafeMutableBytes { output in
                let pixels = output.bindMemory(to: UInt8.self)
                for row in 0..<height {
                    let sourceRow = bytes.advanced(by: row * bitmap.bytesPerRow)
                    let destination = (height - 1 - row) * width
                    for column in 0..<width {
                        let value = Self.coverage(sourceRow.advanced(by: 4 * column), mode: content.mode,
                                                  linearLuminance: content.linearLuminance)
                        let offset = destination + column
                        pixels[offset] = index == 0 ? value : composite.coverage(source: value, destination: pixels[offset])
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: coverage as CFData),
              let mask = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                 bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return false }
        context.clip(to: rect, mask: mask)
        if single, let content = sources.first?.content {
            context.addPath(content.region)
            context.clip()
        }
        return true
    }

    /// @brief 预计算的 8 位 sRGB 分量到线性 RGB（0...1）的查找表。
    private static let linearComponents: [Double] = (0...255).map {
        let value = Double($0) / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    /**
     * @brief 从单个预乘 RGBA 像素中提取 8 位遮罩覆盖率值。
     *
     * @param pixel 指向 4 字节预乘 RGBA 像素首地址的指针。
     * @param mode 覆盖率提取模式（`.alpha` 或 `.luminance`）。
     * @param linearLuminance 亮度模式下是否在线性 RGB 空间计算亮度权重。
     * @return 提取得到的 8 位灰度覆盖率值（0...255）。
     */
    private static func coverage(_ pixel: UnsafePointer<UInt8>, mode: Mode, linearLuminance: Bool) -> UInt8 {
        let alpha = pixel[3]
        if mode == .alpha || alpha == 0 { return alpha }
        if linearLuminance {
            func linear(_ channel: UInt8) -> Double {
                let unassociated = (Int(channel) * 255 + Int(alpha) / 2) / Int(alpha)
                return Self.linearComponents[min(255, unassociated)]
            }
            let luminance = 0.2125 * linear(pixel[0]) + 0.7154 * linear(pixel[1]) + 0.0721 * linear(pixel[2])
            return UInt8((luminance * Double(alpha)).rounded())
        }
        // RGB is premultiplied, so the weighted sum already includes the alpha multiplier.
        let luminance = 2125 * Int(pixel[0]) + 7154 * Int(pixel[1]) + 721 * Int(pixel[2])
        return UInt8((luminance + 5000) / 10_000)
    }
}

/**
 * @brief 描述 CSS 遮罩图像的定位盒、裁剪盒、位置、尺寸及重复平铺规则。
 *
 * 定位与绘制矩形均定义在目标元素自身的局部坐标系中。
 */
struct EBookMaskImage {
    /**
     * @brief CSS `mask-origin` 与 `mask-clip` 支持的参考盒模型类型。
     */
    enum Box: String {
        /// @brief 边框盒（`border-box`）。
        case border = "border-box"
        /// @brief 内边距盒（`padding-box`）。
        case padding = "padding-box"
        /// @brief 内容盒（`content-box`）。
        case content = "content-box"
        /// @brief SVG 填充包围盒（`fill-box`）。
        case fill = "fill-box"
        /// @brief SVG 描边包围盒（`stroke-box`）。
        case stroke = "stroke-box"
        /// @brief SVG 视口盒（`view-box`）。
        case view = "view-box"
        /// @brief 不对遮罩绘制区域执行裁剪（`no-clip`）。
        case noClip = "no-clip"
    }

    /**
     * @brief 目标元素可供遮罩定位和裁剪参考的局部几何区域集合。
     */
    enum Geometry {
        /// @brief SVG 元素的填充盒、描边盒与视口盒。
        case svg(fill: Rect2D, stroke: Rect2D, viewport: Rect2D)
        /// @brief HTML 元素的边框盒、内边距盒、内容盒及圆角信息。
        case html(border: Rect2D, padding: Rect2D, content: Rect2D, corners: EBookBoxCorners)

        /**
         * @brief 返回指定参考盒类型对应的局部矩形。
         *
         * @param box 目标参考盒类型。
         * @return 对应的局部坐标矩形。
         */
        func rect(for box: Box) -> Rect2D {
            switch self {
            case let .svg(fill, stroke, viewport):
                switch box {
                case .border, .stroke: return stroke
                case .view: return viewport
                default: return fill
                }
            case let .html(border, padding, content, _):
                switch box {
                case .content, .fill: return content
                case .padding: return padding
                default: return border
                }
            }
        }

        /**
         * @brief 返回指定参考盒类型对应的裁剪路径（HTML 盒会保留内缩后的圆角）。
         *
         * @param box 目标参考盒类型。
         * @return 局部坐标系下的裁剪路径；矩形为空时返回空路径。
         */
        func path(for box: Box) -> BookPath {
            let rect = rect(for: box)
            guard !rect.isEmpty else { return BookPath() }
            guard case let .html(border, _, _, corners) = self else { return BookPath(rect: rect, transform: nil) }
            if rect == border { return corners.path(in: border) }
            let insets = EBookBoxInsets(top: rect.minY - border.minY, right: border.maxX - rect.maxX,
                                             bottom: border.maxY - rect.maxY, left: rect.minX - border.minX)
            return corners.inset(insets, in: border)
        }
    }

    /**
     * @brief 单轴方向上的遮罩平铺重复模式（对应 CSS `mask-repeat`）。
     */
    enum Repeat: String {
        /// @brief 连续平铺重复（`repeat`）。
        case repeatImage = "repeat"
        /// @brief 仅绘制一次不重复（`no-repeat`）。
        case noRepeat = "no-repeat"
        /// @brief 尽可能完整重复并均匀分配间隙（`space`）。
        case space
        /// @brief 缩放瓦片尺寸以整数倍铺满定位区域（`round`）。
        case round

        /**
         * @brief 解析 `mask-repeat` 属性值为水平与垂直方向上的重复模式对。
         *
         * @param value 已去除多余逗号拆分的单层重复模式字符串（如 `"repeat-x"` 或 `"space no-repeat"`）。
         * @return 成功时返回 `(horizontal, vertical)` 元组，语法无效时返回 `nil`。
         */
        static func pair(_ value: String) -> (Self, Self)? {
            let parts = value.split(whereSeparator: \.isWhitespace).map(String.init)
            if parts == ["repeat-x"] { return (.repeatImage, .noRepeat) }
            if parts == ["repeat-y"] { return (.noRepeat, .repeatImage) }
            guard (1...2).contains(parts.count), let first = Self(rawValue: parts[0]),
                  let last = Self(rawValue: parts[parts.count - 1]) else { return nil }
            return (first, last)
        }
    }

    /**
     * @brief 表示 CSS `<position>` 语法解析出的二维锚点位置。
     */
    struct Position {
        /**
         * @brief 定位锚点所属的坐标轴。
         */
        enum Axis {
            /// @brief 水平 X 轴。
            case x
            /// @brief 垂直 Y 轴。
            case y
        }

        /**
         * @brief 单轴上的边缘锚点及其可选偏移量。
         */
        struct Anchor {
            /// @brief 相对剩余空间的比例位置（0 表示起点，0.5 表示居中，1 表示终点）。
            let edge: Double
            /// @brief 相对参考边缘的额外长度或百分比偏移量。
            var length: EBookCSSMeasurement?
            /// @brief 指示偏移量是否从终点边向内计算（如 `right 10px` 或 `bottom 5%`）。
            var fromEnd = false
            /// @brief 指示逻辑水平锚点在从右到左（RTL）书写方向下是否需要镜像翻转。
            var mirrorsInRightToLeft = false

            /**
             * @brief 根据剩余可用空间与书写方向计算最终像素偏移量。
             *
             * @param freeSpace 定位区域尺寸减去图像尺寸后的可用空间。
             * @param em 当前字体字号（用于解析 `em` 单位）。
             * @param viewport 可选视口尺寸（用于解析视口相对单位）。
             * @param rightToLeft 是否处于从右到左的布局环境。
             * @return 从定位区域起点算起的坐标偏移量。
             */
            func offset(freeSpace: Double, em: Double, viewport: Size2D? = nil, rightToLeft: Bool = false) -> Double {
                let extra = length?.resolve(relative: freeSpace, em: em, viewport: viewport) ?? 0
                let mirrored = rightToLeft && mirrorsInRightToLeft
                return freeSpace * (mirrored ? 1 - edge : edge) + (fromEnd != mirrored ? -extra : extra)
            }
        }
        /// @brief 水平方向定位锚点。
        let x: Anchor
        /// @brief 垂直方向定位锚点。
        let y: Anchor

        /**
         * @brief 将单个 CSS 方位关键词解析为指定轴上的锚点。
         *
         * @param token 小写方位关键词（如 `left`、`center`、`inline-start`）。
         * @param axis 目标坐标轴。
         * @param logical 是否允许逻辑方向关键词（如 `x-start`、`inline-end`、`block-start`）。
         * @return 匹配时返回对应锚点，否则返回 `nil`。
         */
        static func anchor(_ token: String, axis: Axis, logical: Bool) -> Anchor? {
            switch (token, axis) {
            case ("center", _): return Anchor(edge: 0.5)
            case ("left", .x), ("top", .y): return Anchor(edge: 0)
            case ("right", .x), ("bottom", .y): return Anchor(edge: 1)
            default: break
            }
            guard logical else { return nil }
            switch (token, axis) {
            case ("x-start", .x), ("inline-start", .x): return Anchor(edge: 0, mirrorsInRightToLeft: true)
            case ("x-end", .x), ("inline-end", .x): return Anchor(edge: 1, mirrorsInRightToLeft: true)
            case ("y-start", .y), ("block-start", .y): return Anchor(edge: 0)
            case ("y-end", .y), ("block-end", .y): return Anchor(edge: 1)
            default: return nil
            }
        }

        /**
         * @brief 解析 1 至 4 个词元组成的 CSS 位置语法（支持 `mask-position` 与基础形状定位）。
         *
         * @param value 待解析的位置属性字符串。
         * @param forBasicShape 是否按 CSS 基础形状规则启用逻辑关键字及视口单位。
         * @return 解析成功时返回 `Position`，语法非法时返回 `nil`。
         */
        static func parse(_ value: String, forBasicShape: Bool = false) -> Position? {
            let parts = EBookCSS.words(in: value[...]).map { $0.lowercased() }
            let center = Anchor(edge: 0.5)
            func horizontal(_ token: String) -> Anchor? { anchor(token, axis: .x, logical: forBasicShape) }
            func vertical(_ token: String) -> Anchor? { anchor(token, axis: .y, logical: forBasicShape) }
            func measurement(_ token: String) -> EBookCSSMeasurement? {
                guard forBasicShape || EBookMaskImage.isLength(token) else { return nil }
                return EBookCSSMeasurement(token, allowsViewportUnits: forBasicShape)
            }
            func length(_ token: String) -> Anchor? {
                measurement(token).map { Anchor(edge: 0, length: $0) }
            }
            if parts.count == 1 {
                if let x = horizontal(parts[0]) ?? length(parts[0]) { return Position(x: x, y: center) }
                if let y = vertical(parts[0]) { return Position(x: center, y: y) }
            }
            if parts.count == 2 {
                if forBasicShape, parts.allSatisfy({ ["start", "center", "end"].contains($0) }) {
                    let y = vertical(parts[0] == "center" ? "center" : "block-" + parts[0])!
                    let x = horizontal(parts[1] == "center" ? "center" : "inline-" + parts[1])!
                    return Position(x: x, y: y)
                }
                if let x = horizontal(parts[0]) ?? length(parts[0]),
                   let y = vertical(parts[1]) ?? length(parts[1]) { return Position(x: x, y: y) }
                if let y = vertical(parts[0]), let x = horizontal(parts[1]) { return Position(x: x, y: y) }
            }
            if forBasicShape, parts.count == 4, ["start", "end"].contains(parts[0]), ["start", "end"].contains(parts[2]),
               let dy = measurement(parts[1]), let dx = measurement(parts[3]) {
                let y = Anchor(edge: parts[0] == "end" ? 1 : 0, length: dy, fromEnd: parts[0] == "end")
                let x = Anchor(edge: parts[2] == "end" ? 1 : 0, length: dx, fromEnd: parts[2] == "end", mirrorsInRightToLeft: true)
                return Position(x: x, y: y)
            }
            guard (3...4).contains(parts.count) else { return nil }
            var x: Anchor?
            var y: Anchor?
            var centers = 0
            var index = 0
            while index < parts.count {
                let token = parts[index]
                index += 1
                if token == "center" {
                    centers += 1
                } else {
                    guard var anchor = horizontal(token) ?? vertical(token) else { return nil }
                    if index < parts.count, let length = measurement(parts[index]) {
                        anchor.length = length
                        anchor.fromEnd = anchor.edge == 1
                        index += 1
                    }
                    if horizontal(token) != nil {
                        guard x == nil else { return nil }
                        x = anchor
                    } else {
                        guard y == nil else { return nil }
                        y = anchor
                    }
                }
            }
            guard (x == nil ? 1 : 0) + (y == nil ? 1 : 0) == centers else { return nil }
            return Position(x: x ?? center, y: y ?? center)
        }
    }

    /**
     * @brief 表示 CSS `mask-size` 的缩放策略。
     */
    enum Size {
        /// @brief 等比缩放以完全覆盖定位区域（`cover`）。
        case cover
        /// @brief 等比缩放以完整容纳在定位区域内（`contain`）。
        case contain
        /// @brief 显式指定的宽高尺寸（`nil` 表示 `auto`）。
        case dimensions(EBookCSSMeasurement?, EBookCSSMeasurement?)

        /**
         * @brief 解析 CSS `mask-size` 属性字符串。
         *
         * @param value 待解析的尺寸字符串（如 `"cover"`、`"50% auto"`）。
         * @param allowsViewportUnits 是否允许视口相对单位。
         * @return 解析成功时返回 `Size`，非法输入返回 `nil`。
         */
        static func parse(_ value: String, allowsViewportUnits: Bool = false) -> Size? {
            if value == "cover" { return .cover }
            if value == "contain" { return .contain }
            let parts = EBookCSS.words(in: value[...])
            guard (1...2).contains(parts.count) else { return nil }
            var dimensions: [EBookCSSMeasurement?] = []
            for part in parts {
                if part == "auto" { dimensions.append(nil) }
                else if let length = EBookCSSMeasurement(String(part), nonnegative: true, allowsViewportUnits: allowsViewportUnits) {
                    dimensions.append(length)
                } else { return nil }
            }
            return .dimensions(dimensions[0], dimensions.count == 2 ? dimensions[1] : nil)
        }

        /**
         * @brief 按给定宽高比在目标盒内计算 `contain` 或 `cover` 适配尺寸。
         *
         * @param ratio 图像固有宽高比；无固有比例时直接返回目标盒尺寸。
         * @param box 目标定位盒尺寸。
         * @param cover 为 `true` 时使用 `cover` 适配，否则使用 `contain` 适配。
         * @return 适配后的瓦片尺寸。
         */
        private func fitting(ratio: Double?, in box: Size2D, cover: Bool = false) -> Size2D {
            guard let ratio else { return box }
            let widthAtFullHeight = box.height * ratio
            if cover ? widthAtFullHeight < box.width : widthAtFullHeight > box.width {
                return Size2D(width: box.width, height: box.width / ratio)
            }
            return Size2D(width: widthAtFullHeight, height: box.height)
        }

        /**
         * @brief 结合图像固有尺寸、定位区域与 `round` 重复规则解析最终单个瓦片尺寸。
         *
         * @param intrinsic 遮罩图像的固有尺寸与宽高比信息；渐变等无固有尺寸时为 `nil`。
         * @param box 遮罩定位区域矩形。
         * @param em 当前字体字号。
         * @param viewport 可选视口尺寸。
         * @param repeatX 水平方向重复模式。
         * @param repeatY 垂直方向重复模式。
         * @return 解析后的瓦片宽高；尺寸退化时返回 `.zero`。
         */
        func resolve(intrinsic: EBookImageIntrinsicSize?, in box: Rect2D, em: Double, viewport: Size2D?,
                     repeatX: Repeat, repeatY: Repeat) -> Size2D {
            let size: Size2D
            var autoWidth = false
            var autoHeight = false
            let ratio = intrinsic?.ratio
            switch self {
            case .cover: size = fitting(ratio: ratio, in: box.size, cover: true)
            case .contain: size = fitting(ratio: ratio, in: box.size)
            case let .dimensions(x, y):
                autoWidth = x == nil
                autoHeight = y == nil
                let authoredWidth = x?.resolve(relative: box.width, em: em, viewport: viewport)
                let authoredHeight = y?.resolve(relative: box.height, em: em, viewport: viewport)
                let hasSpecifiedSize = authoredWidth != nil || authoredHeight != nil
                let width = authoredWidth ?? (hasSpecifiedSize ? nil : intrinsic?.width)
                let height = authoredHeight ?? (hasSpecifiedSize ? nil : intrinsic?.height)
                switch (width, height) {
                case let (width?, height?):
                    size = Size2D(width: width, height: height)
                case let (width?, nil):
                    size = Size2D(width: width, height: ratio.map { width / $0 } ?? intrinsic?.height ?? box.height)
                case let (nil, height?):
                    size = Size2D(width: ratio.map { height * $0 } ?? intrinsic?.width ?? box.width, height: height)
                case (nil, nil):
                    size = fitting(ratio: ratio, in: box.size)
                }
            }
            guard size.width > 0, size.height > 0 else { return .zero }
            var width = size.width
            var height = size.height
            if repeatX == .round { width = box.width / max(1, (box.width / width).rounded()) }
            if repeatY == .round { height = box.height / max(1, (box.height / height).rounded()) }
            if ratio != nil {
                if repeatX == .round, repeatY != .round, autoHeight { height *= width / size.width }
                if repeatY == .round, repeatX != .round, autoWidth { width *= height / size.height }
            }
            return Size2D(width: width, height: height)
        }
    }

    /**
     * @brief 校验字符串是否为受支持的遮罩长度或百分比词元。
     *
     * @param value 待校验的 CSS 词元字符串。
     * @param negative 是否允许负值，默认为 `true`。
     * @return 为合法长度或百分比且满足符号约束时返回 `true`。
     */
    static func isLength(_ value: String, negative: Bool = true) -> Bool {
        guard value.hasSuffix("%") || ["px", "pt", "em"].contains(where: value.hasSuffix) || Double(value) == 0,
              let length = EBookFixedPage.length(value, relative: 100) else { return false }
        return negative || length >= 0
    }

    /// @brief 遮罩定位参考盒（`mask-origin`）。
    let origin: Box
    /// @brief 遮罩绘制裁剪盒（`mask-clip`）。
    let clip: Box
    /// @brief 遮罩图像起始对齐位置（`mask-position`）。
    let position: Position
    /// @brief 遮罩图像缩放规则（`mask-size`）。
    let size: Size
    /// @brief 水平方向平铺模式。
    let horizontal: Repeat
    /// @brief 垂直方向平铺模式。
    let vertical: Repeat

    /**
     * @brief 表示已解算的遮罩图像平铺几何及绘制器。
     *
     * 需要重复平铺的图像会在局部坐标系下光栅化一次，再交由 Core Graphics 平铺绘制。
     */
    struct Tiles {
        /// @brief 首个瓦片在元素局部坐标系中的位置与尺寸。
        let first: Rect2D
        /// @brief 平铺周期尺寸（含 `space` 间隔）；非重复绘制时为 `.zero`。
        let tileSize: Size2D
        /// @brief 映射到页面坐标系后的有效绘制裁剪路径。
        let region: BookPath
        /// @brief 从元素局部坐标系到页面坐标系的仿射变换。
        let transform: Affine2D

        /**
         * @brief 判断页面坐标系下的给定点是否落在任一有效瓦片内部。
         *
         * @param point 页面坐标系中的测试点。
         * @return 点位于裁剪区域且命中实际瓦片绘制区时返回 `true`。
         */
        func contains(_ point: Point2D) -> Bool {
            guard region.contains(point) else { return false }
            let local = point.applying(transform.inverted())
            guard tileSize != .zero else { return first.contains(local) }
            func offset(_ value: Double, period: Double) -> Double {
                let remainder = value.truncatingRemainder(dividingBy: period)
                return remainder < 0 ? remainder + period : remainder
            }
            return offset(local.x - first.minX, period: tileSize.width) < first.width
                && offset(local.y - first.minY, period: tileSize.height) < first.height
        }

        /**
         * @brief 在目标图形上下文中绘制单个瓦片或平铺重复图案。
         *
         * @param context 目标 Core Graphics 上下文。
         * @param limit 单次离屏瓦片光栅化允许的最大像素预算。
         * @param paint 实际绘制单个瓦片内容的回调，参数依次为绘制矩形、目标上下文与建议解码尺寸。
         */
        func draw(in context: CGContext, limit: Int, paint: (Rect2D, CGContext, Double) -> Void) {
            context.saveGState()
            defer { context.restoreGState() }
            context.concatenate(transform)
            let device = context.bookDevice
            let scaleX = hypot(device.a, device.b)
            let scaleY = hypot(device.c, device.d)
            let decodeSize = max(first.width * scaleX, first.height * scaleY)
            guard scaleX.isFinite, scaleY.isFinite, decodeSize.isFinite else { return }
            if tileSize == .zero {
                paint(first, context, decodeSize)
                return
            }
            // A period below one sample needs a raster representation at the device's sampling rate.
            let period = Size2D(width: max(tileSize.width, 1 / scaleX), height: max(tileSize.height, 1 / scaleY))
            guard period.width.isFinite, period.height.isFinite else { return }
            let targetWidth = max(1, period.width * scaleX)
            let targetHeight = max(1, period.height * scaleY)
            guard targetWidth.isFinite, targetHeight.isFinite else { return }
            let factor = min(1, 4096 / targetWidth, 4096 / targetHeight,
                             sqrt(Double(limit) / targetWidth / targetHeight))
            let width = max(1, Int((targetWidth * factor).rounded(.down)))
            let height = max(1, Int((targetHeight * factor).rounded(.down)))
            guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: sRGB,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            bitmap.translateBy(x: 0, y: Double(height))
            bitmap.scaleBy(x: Double(width) / period.width, y: -Double(height) / period.height)
            let sampleX = period.width / tileSize.width
            let sampleY = period.height / tileSize.height
            guard sampleX.isFinite, sampleY.isFinite else { return }
            bitmap.scaleBy(x: sampleX, y: sampleY)
            paint(Rect2D(origin: .zero, size: first.size), bitmap, max(1, decodeSize * factor))
            guard let image = bitmap.makeImage() else { return }
            context.translateBy(x: first.minX, y: first.minY + period.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: Rect2D(origin: .zero, size: period), byTiling: true)
        }
    }

    /**
     * @brief 根据目标几何信息与可见区域计算具体的遮罩平铺方案。
     *
     * @param intrinsic 遮罩图像的固有尺寸信息，无固有尺寸时为 `nil`。
     * @param geometry 目标元素的参考盒几何定义。
     * @param transform 从元素局部坐标系到页面坐标系的仿射变换。
     * @param visible 页面坐标系下的可见裁剪矩形。
     * @param em 当前字体字号。
     * @param viewport 可选视口尺寸。
     * @param rightToLeft 是否处于从右到左布局环境。
     * @param positioningArea 可选的显式定位区域覆盖值；为 `nil` 时按 `origin` 取盒。
     * @return 计算出的平铺方案；若定位区为空、变换不可逆或无可见绘制区域则返回 `nil`。
     */
    func tiles(intrinsic: EBookImageIntrinsicSize?, geometry: Geometry, transform: Affine2D,
               visible: Rect2D, em: Double, viewport: Size2D? = nil, rightToLeft: Bool = false,
               positioningArea: Rect2D? = nil) -> Tiles? {
        let positioning = positioningArea ?? geometry.rect(for: origin)
        let determinant = transform.a * transform.d - transform.b * transform.c
        guard !positioning.isEmpty, determinant.isFinite, determinant != 0 else { return nil }
        let local = visible.applying(transform.inverted())
        var painting = clip == .noClip ? local : geometry.rect(for: clip).intersection(local)
        let tile = size.resolve(intrinsic: intrinsic, in: positioning, em: em, viewport: viewport,
                                repeatX: horizontal, repeatY: vertical)
        guard tile.width > 0, tile.height > 0, tile.width.isFinite, tile.height.isFinite else { return nil }

        func axis(_ repeatMode: Repeat, _ anchor: Position.Anchor, start: Double, extent: Double, tile: Double)
            -> (first: Double, step: Double?) {
            if repeatMode == .space {
                let count = (extent / tile).rounded(.down)
                if count >= 2 { return (start, max(tile, (extent - tile) / (count - 1))) }
            }
            let aligned = start + anchor.offset(freeSpace: extent - tile, em: em, viewport: viewport, rightToLeft: rightToLeft)
            return (aligned, repeatMode == .repeatImage || repeatMode == .round ? tile : nil)
        }
        let x = axis(horizontal, position.x, start: positioning.minX, extent: positioning.width, tile: tile.width)
        let y = axis(vertical, position.y, start: positioning.minY, extent: positioning.height, tile: tile.height)
        guard x.first.isFinite, y.first.isFinite else { return nil }
        let first = Rect2D(origin: Point2D(x: x.first, y: y.first), size: tile)
        if x.step == nil {
            painting = painting.intersection(Rect2D(x: first.minX, y: painting.minY, width: tile.width, height: painting.height))
        }
        if y.step == nil {
            painting = painting.intersection(Rect2D(x: painting.minX, y: first.minY, width: painting.width, height: tile.height))
        }
        guard !painting.isEmpty else { return nil }
        let repeating = !first.contains(painting) && (x.step != nil || y.step != nil)
        let tileSize = repeating ? Size2D(width: x.step ?? tile.width, height: y.step ?? tile.height) : .zero
        return Tiles(first: first, tileSize: tileSize,
                     region: EBookSVGClips.map(BookPath(rect: painting, transform: nil), through: transform), transform: transform)
    }
}

/**
 * @brief 负责解析、校验并规划 SVG `<mask>` 定义及 CSS 遮罩属性。
 *
 * 在不将 `<mask>` 定义内容视为正文文本或页面直接图元的前提下，
 * 追踪引用依赖、验证特性支持度并生成可供页面渲染器消费的遮罩计划。
 */
final class EBookSVGMasks {
    /// @brief 章节 DOM 元素类型别名。
    typealias Element = EBookChapter.Element
    /// @brief 遮罩覆盖率模式类型别名。
    typealias Mode = EBookSVGMask.Mode
    /// @brief SVG 资源解析作用域类型别名。
    typealias Scope = EBookSVGResources.Scope

    /**
     * @brief 已解算的 SVG `<mask>` 元素渲染计划。
     */
    struct DefinitionPlan {
        /// @brief 指向该 `<mask>` 定义的完整资源引用（含文档路径与片段 ID）。
        let reference: EBookReference
        /// @brief `<mask>` 定义所在的文档作用域。
        let scope: Scope
        /// @brief 对应的 `<mask>` DOM 元素。
        let element: Element
        /// @brief 映射到页面坐标系的遮罩裁剪区域路径。
        let region: BookPath
        /// @brief 渲染遮罩子内容时使用的仿射变换矩阵。
        let transform: Affine2D
        /// @brief 解析遮罩子内容百分比长度时使用的视口尺寸。
        let viewport: Size2D
        /// @brief 最终生效的遮罩覆盖率提取模式。
        let mode: Mode
        /// @brief 是否依据继承的 `color-interpolation: linearRGB` 执行线性亮度转换。
        let linearLuminance: Bool
    }

    /**
     * @brief 单层遮罩经解析后可执行的渲染计划。
     */
    enum Plan {
        /// @brief 引用 SVG `<mask>` 元素的矢量遮罩计划。
        case svg(DefinitionPlan)
        /// @brief 引用外部位图或 SVG 图像资源的遮罩计划。
        case image(EBookReference, Mode, EBookMaskImage, intrinsic: EBookImageIntrinsicSize?)
        /// @brief 使用 CSS 渐变生成的遮罩计划。
        case gradient(EBookCSSGradient, Mode, EBookMaskImage, RGBColor)
    }

    /**
     * @brief 解析单层 `mask-image` 得到的原始图像来源。
     */
    private enum ImageSource {
        /// @brief 显式 `none`，不产生遮罩内容。
        case none
        /// @brief URL 引用（可能指向 `<mask>` 定义或图像资源）。
        case url(String)
        /// @brief CSS 渐变函数。
        case gradient(EBookCSSGradient)
    }

    /// @brief SVG `<mask>` 定义三元组：完整引用、所属作用域与对应元素。
    private typealias MaskDefinition = (reference: EBookReference, scope: Scope, element: Element)

    /**
     * @brief URL 遮罩引用经资源查找后的目标分类。
     */
    private enum URLTarget {
        /// @brief 命中同文档或外部文档中的 SVG `<mask>` 元素定义。
        case definition(MaskDefinition)
        /// @brief 命中可直接绘制的图像资源引用（标记其是否为 SVG 文档）。
        case image(address: EBookReference, isSVG: Bool)
    }

    /**
     * @brief 由 CSS 遮罩属性列表对齐展开的单层遮罩引用描述。
     */
    private struct LayerReference {
        /// @brief 该层的遮罩图像源。
        let source: ImageSource
        /// @brief 该层显式声明的遮罩模式；为 `match-source` 时取 `nil`。
        let mode: Mode?
        /// @brief 该层与下层的合成操作符。
        let composite: EBookSVGMask.Composite
        /// @brief 该层的定位、裁剪、尺寸与重复规则。
        let image: EBookMaskImage
    }

    /**
     * @brief 样式属性集合中遮罩声明的整体解析结果。
     */
    private enum Source {
        /// @brief 未声明遮罩或仅为单个 `none`。
        case none
        /// @brief 成功解析出的一组多层遮罩引用。
        case layers([LayerReference])
        /// @brief 包含当前引擎不支持的遮罩语法或取值。
        case unsupported
    }

    /// @brief 允许递归嵌套遮罩的最大深度上限，用于防止循环引用与栈溢出。
    private static let maximumDepth = 64
    /// @brief 遮罩验证与展开阶段允许访问的最大节点总数上限。
    static let maximumExpandedNodes = 100_000
    /// @brief 当前页面章节对应的主解析作用域。
    private let page: Scope
    /// @brief 可选的跨文档 SVG 资源管理器。
    private let resources: EBookSVGResources?
    /// @brief 已通过顶层校验的 `<mask>` 引用及其验证视口缓存。
    private var validated: [EBookReference: Size2D] = [:]
    /// @brief 校验阶段剩余可遍历的节点预算。
    private var remainingValidationNodes = maximumExpandedNodes

    /**
     * @brief 初始化当前章节的 SVG/CSS 遮罩解析器。
     *
     * @param chapter 当前章节文档模型。
     * @param css 章节关联的样式表。
     * @param children 预先构建的元素路径到子节点列表的映射表。
     * @param resources 可选的跨文档 SVG 资源解析器。
     */
    init(chapter: EBookChapter, css: EBookCSS, children: [[Int]: [Element]], resources: EBookSVGResources?) {
        page = Scope(chapter: chapter, css: css, children: children)
        self.resources = resources
    }

    /**
     * @brief 判断给定样式属性字典是否声明了非 `none` 的遮罩效果。
     *
     * @param properties 元素的计算样式属性表。
     * @return 声明了遮罩（含不支持的遮罩语法）时返回 `true`，否则返回 `false`。
     */
    static func usesMask(_ properties: [String: String]) -> Bool {
        if case .none = source(properties) { return false }
        return true
    }

    /**
     * @brief 在指定作用域下解析遮罩 URL 指向的具体目标（`<mask>` 定义或图像资源）。
     *
     * @param address CSS `url(...)` 中的原始地址字符串。
     * @param origin 发起引用的源文档作用域。
     * @return 匹配到有效 `<mask>` 定义或图像资源时返回 `URLTarget`，否则返回 `nil`。
     */
    private func target(for address: String, in origin: Scope) -> URLTarget? {
        if let definition = definition(address, in: origin) { return .definition(definition) }
        guard origin.chapter.reference.path == page.chapter.reference.path,
              let image = resources?.maskImage(address, from: origin.chapter.reference.path) else { return nil }
        return .image(address: image.address, isSVG: image.isSVG)
    }

    /**
     * @brief 检查给定元素样式中的遮罩声明是否完全受当前渲染器支持。
     *
     * @param properties 元素的样式属性字典。
     * @param viewport 当前渲染视口尺寸。
     * @return 无遮罩或所有引用的遮罩层均受支持时返回 `true`。
     */
    func supports(_ properties: [String: String], viewport: Size2D) -> Bool {
        supports(properties, in: page, viewport: viewport, visited: [])
    }

    /**
     * @brief 判断计算当前遮罩是否依赖目标元素的对象包围盒（`objectBoundingBox`）。
     *
     * @param properties 元素的样式属性字典。
     * @return 任一遮罩层为渐变、图像或使用 `objectBoundingBox` 单位的 `<mask>` 时返回 `true`。
     */
    func needsObjectBounds(_ properties: [String: String]) -> Bool {
        guard case .layers(let layers) = Self.source(properties) else { return false }
        return layers.contains {
            switch $0.source {
            case .none: return false
            case .gradient: return true
            case .url(let address):
                switch target(for: address, in: page) {
                case .definition(let definition):
                    return usesObjectBounds(definition.element) || Self.usesObjectContent(definition.element)
                case .image: return true
                case nil: return false
                }
            }
        }
    }

    /**
     * @brief 收集遮罩元素从祖先链继承的指定绘制样式属性。
     *
     * @param element 目标 DOM 元素。
     * @param scope 元素所在的文档作用域。
     * @param keys 需要继承收集的 CSS/SVG 属性名集合。
     * @return 包含默认 `fill`/`stroke` 及沿祖先链覆盖后的样式字典。
     */
    static func inheritedPaint(for element: Element, in scope: Scope, keys: Set<String>) -> [String: String] {
        var paint: [String: String] = ["fill": "black", "stroke": "none"]
        for count in 0..<element.path.count {
            let path = Array(element.path.prefix(count))
            guard let ancestor = scope.chapter.element(at: path) else { continue }
            for (key, value) in scope.properties(of: ancestor) where keys.contains(key) && value != "inherit" {
                if key == "color", EBookCSSColor.isCurrent(value) { continue }
                paint[key] = value
            }
        }
        return paint
    }

    /**
     * @brief 为给定样式属性生成各遮罩层的渲染计划与合成操作序列。
     *
     * @param properties 元素的样式属性字典。
     * @param objectBounds 被遮罩元素在局部坐标系下的对象包围盒。
     * @param viewport 当前渲染视口尺寸。
     * @param transform 从元素局部坐标系到页面坐标系的仿射变换。
     * @param visited 已进入的 `<mask>` 引用集合，用于避免循环引用。
     * @return 无遮罩时返回 `nil`；语法不受支持时返回空数组；否则返回逐层 `(plan, composite)` 列表。
     */
    func plans(for properties: [String: String], objectBounds: Rect2D, viewport: Size2D, transform: Affine2D,
               visited: Set<EBookReference>) -> [(plan: Plan?, composite: EBookSVGMask.Composite)]? {
        switch Self.source(properties) {
        case .none: return nil
        case .unsupported: return []
        case .layers(let layers):
            return layers.map { layer in
                let plan: Plan?
                switch layer.source {
                case .none: plan = nil
                case .gradient(let gradient):
                    let color = EBookCSSColor.resolve(properties["color"]) ?? RGBColor(gray: 0, alpha: 1)
                    plan = .gradient(gradient, layer.mode ?? .alpha, layer.image, color)
                case .url(let address):
                    switch target(for: address, in: page) {
                    case .definition(let definition):
                        plan = self.plan(for: definition, mode: layer.mode, objectBounds: objectBounds, viewport: viewport,
                                         transform: transform, visited: visited).map(Plan.svg)
                    case .image(let reference, let isSVG):
                        plan = self.imagePlan(for: reference, isSVG: isSVG, mode: layer.mode ?? .alpha, placement: layer.image)
                    case nil:
                        plan = nil
                    }
                }
                return (plan, layer.composite)
            }
        }
    }

    /**
     * @brief 为位图或外部 SVG 图像资源构造遮罩渲染计划。
     *
     * @param reference 图像资源引用。
     * @param isSVG 指示目标资源是否为 SVG 文档（需要读取固有尺寸）。
     * @param mode 遮罩覆盖率模式。
     * @param placement 遮罩图像的定位与平铺配置。
     * @return 构建成功时返回 `.image` 计划；SVG 资源不可用时返回 `nil`。
     */
    private func imagePlan(for reference: EBookReference, isSVG: Bool, mode: Mode, placement: EBookMaskImage) -> Plan? {
        let intrinsic: EBookImageIntrinsicSize?
        if isSVG {
            guard case .document(let document, _) = resources?.image(for: reference) else { return nil }
            intrinsic = document.intrinsicSize
        } else { intrinsic = nil }
        return .image(reference, mode, placement, intrinsic: intrinsic)
    }

    /**
     * @brief 为 SVG `<mask>` 元素定义计算区域路径、内容变换及渲染计划。
     *
     * @param definition 已定位的 `<mask>` 定义三元组。
     * @param mode CSS `mask-mode` 指定的覆盖模式；为 `nil` 时回退到元素自身的 `mask-type` 或 `.luminance`。
     * @param objectBounds 被遮罩元素的对象包围盒。
     * @param viewport 当前渲染视口尺寸。
     * @param transform 从元素局部坐标系到页面坐标系的仿射变换。
     * @param visited 已访问的 `<mask>` 引用集合。
     * @return 构建成功时返回 `DefinitionPlan`；若触发循环、超深或区域为空则返回 `nil`。
     */
    private func plan(for definition: MaskDefinition, mode: Mode?, objectBounds: Rect2D, viewport: Size2D,
                      transform: Affine2D, visited: Set<EBookReference>) -> DefinitionPlan? {
        let (reference, scope, element) = definition
        guard visited.count < Self.maximumDepth, !visited.contains(reference) else { return nil }
        let objectRegion = usesObjectBounds(element)
        let objectContent = Self.usesObjectContent(element)
        guard !(objectRegion || objectContent) || !objectBounds.isEmpty else { return nil }
        let style = scope.properties(of: element)
        let size = objectRegion ? Size2D(width: 1, height: 1) : viewport
        let x = EBookFixedPage.length(style["x"] ?? "-10%", relative: size.width) ?? 0
        let y = EBookFixedPage.length(style["y"] ?? "-10%", relative: size.height) ?? 0
        let width = EBookFixedPage.length(style["width"] ?? "120%", relative: size.width) ?? 0
        let height = EBookFixedPage.length(style["height"] ?? "120%", relative: size.height) ?? 0
        guard width > 0, height > 0 else { return nil }
        let fractionToPage = if objectRegion || objectContent {
            Affine2D(translationX: objectBounds.minX, y: objectBounds.minY)
                .scaledBy(x: objectBounds.width, y: objectBounds.height).concatenating(transform)
        } else { transform }
        let regionTransform = objectRegion ? fractionToPage : transform
        let rect = Rect2D(x: x, y: y, width: width, height: height)
        let region = EBookSVGClips.map(BookPath(rect: rect, transform: nil), through: regionTransform)
        let mode = mode ?? style["mask-type"].flatMap(Mode.init(rawValue:)) ?? .luminance
        let linear = inheritedColorInterpolation(at: element.path, in: scope) == "linearrgb"
        return DefinitionPlan(reference: reference, scope: scope, element: element, region: region,
                              transform: objectContent ? fractionToPage : transform,
                              viewport: objectContent ? Size2D(width: 1, height: 1) : viewport,
                              mode: mode, linearLuminance: linear)
    }

    /**
     * @brief 递归验证指定作用域下样式属性中的遮罩声明是否受支持。
     *
     * @param properties 待检查的样式属性字典。
     * @param origin 属性所属的文档作用域。
     * @param viewport 当前视口尺寸。
     * @param visited 已访问的 `<mask>` 引用集合，用于检测循环引用。
     * @return 所有引用遮罩均合法且受支持时返回 `true`。
     */
    private func supports(_ properties: [String: String], in origin: Scope, viewport: Size2D, visited: Set<EBookReference>) -> Bool {
        switch Self.source(properties) {
        case .none: return true
        case .unsupported: return false
        case .layers(let layers):
            return layers.allSatisfy {
                guard case .url(let address) = $0.source else { return true }
                switch target(for: address, in: origin) {
                case .definition(let definition):
                    return supports(definition, in: origin, viewport: viewport, visited: visited)
                case .image(let reference, isSVG: true):
                    return resources?.image(for: reference).supported ?? true
                case .image, nil:
                    return true
                }
            }
        }
    }

    /**
     * @brief 验证单个 `<mask>` 定义及其子树内容是否符合受支持的 SVG 遮罩子集。
     *
     * @param definition 待验证的 `<mask>` 定义三元组。
     * @param origin 发起引用的源文档作用域。
     * @param viewport 当前视口尺寸。
     * @param visited 已访问的 `<mask>` 引用集合。
     * @return 该 `<mask>` 定义及其子元素均受支持且未超预算时返回 `true`。
     */
    private func supports(_ definition: MaskDefinition, in origin: Scope, viewport: Size2D, visited: Set<EBookReference>) -> Bool {
        let (reference, scope, element) = definition
        guard remainingValidationNodes > 0, visited.count < Self.maximumDepth,
              !visited.contains(reference), !Task.isCancelled else { return false }
        remainingValidationNodes -= 1
        let contentViewport = Self.usesObjectContent(element) ? Size2D(width: 1, height: 1) : viewport
        if visited.isEmpty, validated[reference] == contentViewport { return true }
        let own = scope.properties(of: element)
        if let type = own["mask-type"], Mode(rawValue: type) == nil { return false }
        if let units = Self.unit("maskUnits", in: element), !["objectBoundingBox", "userSpaceOnUse"].contains(units) { return false }
        if let units = Self.unit("maskContentUnits", in: element), !["objectBoundingBox", "userSpaceOnUse"].contains(units) { return false }
        // SVG 1.1 applies author transforms to the graphics in a mask, not to its mask element.
        if let transform = own["transform"], transform != "none" { return false }
        let next = visited.union([reference])
        if !supports(own, in: scope, viewport: contentViewport, visited: next)
            || !supportsChildren(of: element, in: scope, viewport: contentViewport, visited: next) { return false }
        if scope.chapter.reference.path != origin.chapter.reference.path,
           !EBookFixedPage.supportsMaskContent(in: scope, root: element, viewport: contentViewport) { return false }
        if visited.isEmpty { validated[reference] = contentViewport }
        return true
    }

    /**
     * @brief 递归校验父元素下所有可渲染子节点（含 `<use>` 目标）的嵌套遮罩支持情况。
     *
     * @param parent 父级 DOM 元素。
     * @param scope 元素所在的文档作用域。
     * @param viewport 当前内容视口尺寸。
     * @param visited 已访问的 `<mask>` 引用集合。
     * @return 所有子节点均受支持且未超出节点预算时返回 `true`。
     */
    private func supportsChildren(of parent: Element, in scope: Scope, viewport: Size2D, visited: Set<EBookReference>) -> Bool {
        for child in scope.children[parent.path, default: []] {
            if ["defs", "mask", "clippath", "title", "desc", "metadata"].contains(child.name) { continue }
            guard remainingValidationNodes > 0 else { return false }
            remainingValidationNodes -= 1
            if !supports(scope.properties(of: child), in: scope, viewport: viewport, visited: visited) { return false }
            if child.name == "use", let href = child.attributes["href"], href.hasPrefix("#"),
               let reference = href.dropFirst().removingPercentEncoding.flatMap(scope.chapter.element(withFragment:)),
               !supports(scope.properties(of: reference), in: scope, viewport: viewport, visited: visited) { return false }
            if !supportsChildren(of: child, in: scope, viewport: viewport, visited: visited) { return false }
        }
        return true
    }

    /**
     * @brief 追踪指定根元素及其引用的本地遮罩、裁剪路径、标记与 `<use>` 目标所涉及的全部 DOM 元素路径。
     *
     * @param root 起始遍历的根元素。
     * @param clips 当前页面的 SVG 裁剪路径解析器。
     * @return 所有被直接或间接使用到的元素路径集合。
     */
    func elementsUsed(by root: Element, clips: EBookSVGClips) -> Set<[Int]> {
        var paths: Set<[Int]> = []
        let markers = EBookSVGMarkers(page: page, resources: nil)
        func visit(_ element: Element) {
            guard !Task.isCancelled, paths.insert(element.path).inserted else { return }
            let properties = page.properties(of: element)
            if case .layers(let layers) = Self.source(properties) {
                for layer in layers {
                    if case .url(let address) = layer.source, let (reference, _, mask) = definition(address, in: page),
                       reference.path == page.chapter.reference.path { visit(mask) }
                }
            }
            if let clip = clips.localDefinition(properties["clip-path"]) { visit(clip) }
            for property in EBookSVGMarkers.properties {
                if let marker = markers.definition(for: properties[property]) { visit(marker.element) }
            }
            if element.name == "use", let href = properties["href"],
               let reference = EBookReference(href: href, from: page.chapter.reference.path),
               reference.path == page.chapter.reference.path,
               let shape = reference.fragment.flatMap(page.chapter.element(withFragment:)) {
                visit(shape)
            }
            for child in page.children[element.path, default: []]
                where !["defs", "symbol", "mask", "clippath", "marker", "title", "desc", "metadata"].contains(child.name) {
                visit(child)
            }
        }
        visit(root)
        return paths
    }

    /**
     * @brief 将 CSS `mask` 简写属性展开为独立的 `mask-*` 长写属性字典。
     *
     * @param value CSS `mask` 简写属性原始值（支持逗号分隔的多层语法）。
     * @return 展开后的各长写属性字典；若语法无效则返回 `nil`。
     */
    static func shorthand(_ value: String) -> [String: String]? {
        var output: [String: [String]] = [:]
        for component in EBookCSS.components(value[...], separatedBy: ",") {
            var remaining = component.drop(while: \.isWhitespace)
            guard !remaining.isEmpty else { return nil }
            var image: String?
            var mode: String?
            var operation: String?
            var position: [String] = []
            var size: [String] = []
            var repetition: [String] = []
            var boxes: [EBookMaskImage.Box] = []
            var sawSizeSeparator = false
            while !remaining.isEmpty {
                if let rest = EBookCSS.address(in: remaining)?.rest ?? EBookCSSGradient.function(in: remaining)?.rest {
                    guard image == nil else { return nil }
                    image = String(remaining[..<rest.startIndex])
                    remaining = rest.drop(while: \.isWhitespace)
                    continue
                }
                if remaining.first == "/" {
                    guard !sawSizeSeparator, !position.isEmpty else { return nil }
                    sawSizeSeparator = true
                    remaining = remaining.dropFirst().drop(while: \.isWhitespace)
                    continue
                }
                let token = remaining.prefix(while: { !$0.isWhitespace && $0 != "/" })
                let keyword = token.lowercased()
                switch keyword {
                case "none" where image == nil: image = keyword
                case "match-source", "alpha", "luminance":
                    guard mode == nil else { return nil }
                    mode = keyword
                case "add", "subtract", "intersect", "exclude":
                    guard operation == nil else { return nil }
                    operation = keyword
                case "repeat", "no-repeat", "repeat-x", "repeat-y", "space", "round":
                    repetition.append(keyword)
                default:
                    if let box = EBookMaskImage.Box(rawValue: keyword) {
                        boxes.append(box)
                    } else if sawSizeSeparator {
                        size.append(keyword)
                    } else {
                        position.append(keyword)
                    }
                }
                remaining = remaining.dropFirst(token.count).drop(while: \.isWhitespace)
            }
            let positionValue = position.isEmpty ? "0% 0%" : position.joined(separator: " ")
            let sizeValue = size.isEmpty ? "auto" : size.joined(separator: " ")
            let repeatValue = repetition.isEmpty ? "repeat" : repetition.joined(separator: " ")
            guard !sawSizeSeparator || !size.isEmpty,
                  EBookMaskImage.Position.parse(positionValue) != nil,
                  EBookMaskImage.Size.parse(sizeValue) != nil,
                  EBookMaskImage.Repeat.pair(repeatValue) != nil,
                  boxes.count <= 2, boxes.filter({ $0 == .noClip }).count <= 1 else { return nil }
            let origin = boxes.first(where: { $0 != .noClip }) ?? .border
            let clip = boxes.contains(.noClip) ? EBookMaskImage.Box.noClip : (boxes.last ?? .border)
            for (key, value) in ["mask-image": image ?? "none", "mask-mode": mode ?? "match-source",
                                 "mask-composite": operation ?? "add", "mask-position": positionValue,
                                 "mask-size": sizeValue, "mask-repeat": repeatValue,
                                 "mask-origin": origin.rawValue, "mask-clip": clip.rawValue] {
                output[key, default: []].append(value)
            }
        }
        return output.mapValues { $0.joined(separator: ",") }
    }

    /**
     * @brief 合并元素的 `mask` 简写与各 `mask-*` 长写属性并解析为多层遮罩源描述。
     *
     * @param properties 元素的样式属性字典。
     * @return 解析结果：无遮罩（`.none`）、合法图层序列（`.layers`）或不支持（`.unsupported`）。
     */
    private static func source(_ properties: [String: String]) -> Source {
        let presentation = properties["mask"].map { shorthand($0) ?? ["mask-image": $0] } ?? [:]
        guard let images = properties["mask-image"] ?? presentation["mask-image"] else { return .none }
        let imageList = EBookCSS.components(images[...], separatedBy: ",")
        if imageList.count == 1, images.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" { return .none }

        func keywords(_ key: String, default initial: String) -> [String] {
            (properties[key] ?? presentation[key] ?? initial).components(separatedBy: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
        }
        let modes = keywords("mask-mode", default: "match-source")
        let operationNames = keywords("mask-composite", default: "add")
        let operations = operationNames.compactMap(EBookSVGMask.Composite.init(rawValue:))
        let positions = keywords("mask-position", default: "0% 0%")
        let sizes = keywords("mask-size", default: "auto")
        let repetitions = keywords("mask-repeat", default: "repeat")
        let origins = keywords("mask-origin", default: "border-box")
        let clips = keywords("mask-clip", default: "border-box")
        let parsedPositions = positions.compactMap { EBookMaskImage.Position.parse($0) }
        let parsedSizes = sizes.compactMap { EBookMaskImage.Size.parse($0) }
        let parsedRepetitions = repetitions.compactMap(EBookMaskImage.Repeat.pair)
        let parsedOrigins = origins.compactMap(EBookMaskImage.Box.init(rawValue:))
        let parsedClips = clips.compactMap(EBookMaskImage.Box.init(rawValue:))
        guard modes.allSatisfy({ $0 == "match-source" || Mode(rawValue: $0) != nil }),
              operations.count == operationNames.count,
              parsedPositions.count == positions.count, parsedSizes.count == sizes.count,
              parsedRepetitions.count == repetitions.count, parsedOrigins.count == origins.count,
              !parsedOrigins.contains(.noClip), parsedClips.count == clips.count else { return .unsupported }
        func value<T>(at index: Int, in list: [T]) -> T { list[index % list.count] }
        var layers: [LayerReference] = []
        for (index, image) in imageList.enumerated() {
            let source: ImageSource
            if image.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" {
                source = .none
            } else if let address = EBookCSS.address(in: image), address.rest.allSatisfy(\.isWhitespace) {
                source = .url(address.url)
            } else if let function = EBookCSSGradient.function(in: image), function.rest.allSatisfy(\.isWhitespace) {
                source = .gradient(function.gradient)
            } else { return .unsupported }
            let (horizontal, vertical) = value(at: index, in: parsedRepetitions)
            let image = EBookMaskImage(origin: value(at: index, in: parsedOrigins), clip: value(at: index, in: parsedClips),
                                           position: value(at: index, in: parsedPositions), size: value(at: index, in: parsedSizes),
                                           horizontal: horizontal, vertical: vertical)
            layers.append(LayerReference(source: source, mode: Mode(rawValue: value(at: index, in: modes)),
                                         composite: value(at: index, in: operations), image: image))
        }
        return .layers(layers)
    }

    /**
     * @brief 根据地址字符串在当前或外部文档中查找对应的 SVG `<mask>` 元素定义。
     *
     * @param address URL 引用地址字符串。
     * @param origin 发起引用的源文档作用域。
     * @return 找到合法 SVG `<mask>` 元素时返回 `MaskDefinition`，否则返回 `nil`。
     */
    private func definition(_ address: String, in origin: Scope) -> MaskDefinition? {
        guard let reference = EBookReference(href: address, from: origin.chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        let target: Scope
        if reference.path == origin.chapter.reference.path {
            target = origin
        } else {
            // A referenced SVG is static. Its own references stay within that file.
            guard origin.chapter.reference.path == page.chapter.reference.path,
                  let document = try? resources?.document(for: reference) else { return nil }
            target = document.scope
        }
        guard let element = target.chapter.element(withFragment: fragment),
              element.namespace == EBookMarkup.svgNamespace, element.name == "mask" else { return nil }
        return (reference, target, element)
    }

    /**
     * @brief 读取元素上的驼峰或全小写单位属性（如 `maskUnits` / `maskContentUnits`）。
     *
     * @param key 属性名。
     * @param element 目标 DOM 元素。
     * @return 属性原始值；不存在时返回 `nil`。
     */
    private static func unit(_ key: String, in element: Element) -> String? {
        element.attributes[key] ?? element.attributes[key.lowercased()]
    }

    /**
     * @brief 判断 `<mask>` 元素的遮罩区域是否使用 `objectBoundingBox` 单位（SVG 默认值）。
     *
     * @param element `<mask>` DOM 元素。
     * @return 未显式指定为 `userSpaceOnUse` 时返回 `true`。
     */
    private func usesObjectBounds(_ element: Element) -> Bool {
        Self.unit("maskUnits", in: element) != "userSpaceOnUse"
    }

    /**
     * @brief 判断 `<mask>` 元素内部图形内容是否使用 `objectBoundingBox` 坐标系。
     *
     * @param element `<mask>` DOM 元素。
     * @return `maskContentUnits` 为 `objectBoundingBox` 时返回 `true`。
     */
    static func usesObjectContent(_ element: Element) -> Bool {
        unit("maskContentUnits", in: element) == "objectBoundingBox"
    }

    /**
     * @brief 沿祖先链查找指定路径处继承生效的 `color-interpolation` 属性值。
     *
     * @param path 起始元素在章节树中的路径。
     * @param scope 元素所在的文档作用域。
     * @return 最近一个非 `inherit` 的小写 `color-interpolation` 值；未声明时返回 `nil`。
     */
    private func inheritedColorInterpolation(at path: [Int], in scope: Scope) -> String? {
        var path = path
        while let element = scope.chapter.element(at: path) {
            if let value = scope.properties(of: element)["color-interpolation"]?.lowercased(), value != "inherit" {
                return value
            }
            if path.isEmpty { break }
            path.removeLast()
        }
        return nil
    }
}
