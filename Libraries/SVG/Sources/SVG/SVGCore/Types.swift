/**
 * @file Types.swift
 * @brief SVG 引擎的公开错误类型、资源与限制模型、文本布局接口、命中/辅助功能结构以及场景渲染命令定义。
 */

import Foundation
import GraphicsCore
import CSS

/**
 * @brief 表示 SVG 解析、资源加载与场景构建过程中可能抛出的错误类型。
 */
public enum SVGError: Error {
    /// @brief SVG XML 文档格式非法、根节点非 `<svg>`、存在重复或非法 `id`，或包含被禁止的实体声明。
    case invalidDocument
    /// @brief 路径数据、坐标、尺寸、变换矩阵或文本字形映射等几何信息非法或非有限值。
    case invalidGeometry
    /// @brief 包含被安全策略禁止的元素、事件属性、处理指令、外部协议或不受信任的嵌入资源。
    case forbiddenResource
    /// @brief 检测到 `<use>`、渐变、遮罩、滤镜或外部文档之间的循环引用。
    case cyclicReference
    /// @brief 所需的外部资源未能从宿主资源表中解析，关联值为缺失资源的标识。
    case missingResource(String)
    /// @brief 遇到当前引擎不支持的命名空间、元素、滤镜或特性，关联值为对应标识名称。
    case unsupported(String)
    /// @brief 输入大小、树深度、节点访问次数、像素预算或表面字节数超出配置上限。
    case limitExceeded
}

/**
 * @brief 封装宿主为 SVG 文档提供的外部资源二进制数据及其版本标识。
 */
public struct SVGResource: Sendable {
    /// @brief 资源的原始字节内容。
    public let bytes: Data
    /// @brief 资源内容修订版本标识，用于缓存键区分与失效判断。
    public let revision: String

    /**
     * @brief 使用原始字节数据与版本标识初始化外部资源。
     *
     * @param bytes 资源的原始二进制数据。
     * @param revision 资源的修订版本字符串。
     */
    public init(bytes: Data, revision: String) { self.bytes = bytes; self.revision = revision }
}

/**
 * @brief 定义 SVG 解析、场景构建与光栅化阶段的安全资源配额上限。
 */
public struct SVGLimits: Sendable {
    /// @brief 分别表示最大输入字节数 `inputBytes`、最大元素嵌套深度 `depth`、最大节点/操作访问次数 `visits`、最大解码像素总数 `decodedPixels` 与最大离屏表面字节数 `surfaceBytes`。
    let inputBytes, depth, visits, decodedPixels, surfaceBytes, pathElements: Int

    /**
     * @brief 初始化 SVG 资源配额配置并校验各阈值合法性。
     *
     * @param inputBytes 允许的单个文档最大输入字节数，默认 16 MiB，必须大于 0。
     * @param depth 允许的最大 XML/实例嵌套深度，默认 96，范围须在 `1...256`。
     * @param visits 允许的最大节点与展开访问次数，默认 100,000，必须大于 0。
     * @param decodedPixels 允许解码的位图总像素上限，默认 16,777,216，须大于等于 0。
     * @param surfaceBytes 允许分配的离屏缓冲总字节数上限，默认 64 MiB，须大于等于 0。
     * @throws SVGError.limitExceeded 当任意参数超出有效取值范围时抛出。
     */
    public init(inputBytes: Int = 16777216, depth: Int = 96, visits: Int = 100000,
        decodedPixels: Int = 16777216, surfaceBytes: Int = 67108864) throws {
        try self.init(inputBytes: inputBytes, depth: depth, visits: visits, decodedPixels: decodedPixels,
                      surfaceBytes: surfaceBytes, pathElements: 500_000)
    }

    /// Explicit quota for large drawings. Parsing and expansion each enforce it independently.
    public init(inputBytes: Int, depth: Int = 96, visits: Int = 100000,
                decodedPixels: Int = 16777216, surfaceBytes: Int = 67108864, pathElements: Int) throws {
        guard pathElements > 0, pathElements <= 4_000_000 else { throw SVGError.limitExceeded }
        self.pathElements = pathElements
        guard inputBytes > 0, (1...256).contains(depth), visits > 0, decodedPixels >= 0, surfaceBytes >= 0
        else { throw SVGError.limitExceeded }
        self.inputBytes = inputBytes
        self.depth = depth
        self.visits = visits
        self.decodedPixels = decodedPixels
        self.surfaceBytes = surfaceBytes
    }
}

/**
 * @brief 表示 SVG 文档中发现的一条外部资源相对引用。
 */
public struct SVGReference: Sendable {
    /// @brief 引用所在文档或样式表的基准路径 `base`，以及相对引用字符串 `reference`。
    public let base, reference: String
}

/**
 * @brief 由宿主实现的 SVG 文本排版与字形几何生成协议。
 */
public protocol SVGTextProvider: Sendable {
    /**
     * @brief 根据给定的文本内容、样式、显式定位与可选路径约束执行文本排版。
     *
     * @param request 文本排版请求参数。
     * @return 包含文本绘制对象与字形几何的排版结果。
     * @throws 当字体解析、文本塑形或几何构造失败时抛出错误。
     */
    func layout(_ request: SVGTextRequest) throws -> SVGTextLayout
}

/**
 * @brief 封装已校验一致性的 SVG 文本绘制对象与其对应的渲染字形几何数据。
 */
public struct SVGTextLayout: Sendable {
    /// @brief 排版结束后用于衔接后续文本块的下一光标位置（内部流式定位状态）。
    var next: Point2D?
    /// Upright glyph axes differ from the inline axes used by decorations.
    var uprightBaselines: [Affine2D] = []
    var decorationSpacing: [Double] = []
    /// Keep both paints on the same shaped glyph when stroke precedes fill.
    @_spi(MVG) public internal(set) var strokeBeforeFill = false
    /// User-space pen paths in run order. Bitmap and empty glyphs repeat the preceding end.
    @_spi(MVG) public internal(set) var fixedGlyphStrokes: (path: [PathElement2D], ends: [Int])?
    /// Object bounds of the positioned glyph cells in local user space.
    var cellBounds: Rect2D?
    /// @brief 包含字符覆盖范围、簇与光标映射的文本绘制对象。
    public let text: TextBlob
    /// @brief 与 `text` 映射完全一致的字形几何表示，用于绘制与命中测试。
    public let geometry: any TextGeometry

    /**
     * @brief 使用文本绘制对象与字形几何初始化布局结果，并严格验证二者的映射结构完全一致。
     *
     * @param text 文本绘制对象对象，必须携带非空 `mapping`。
     * @param geometry 对应的字形几何对象，其 `mapping` 必须与 `text.mapping` 在覆盖范围、簇、光标与运行字形上逐项匹配。
     * @throws SVGError.invalidGeometry 当 `text.mapping` 缺失或与 `geometry.mapping` 不一致时抛出。
     */
    public init(text: TextBlob, geometry: any TextGeometry) throws {
        let other = geometry.mapping
        guard let mapping = text.mapping, mapping.coverage == other.coverage,
              mapping.clusters.elementsEqual(other.clusters, by: {
                  $0.source == $1.source && $0.runIndex == $1.runIndex && $0.glyphRange == $1.glyphRange
              }), mapping.carets.elementsEqual(other.carets, by: {
                  $0.point == $1.point && $0.affinity == $1.affinity && $0.position == $1.position
              }), mapping.runs.elementsEqual(other.runs, by: { a, b in
                  a.font == b.font && a.fontSize == b.fontSize && a.orientation == b.orientation &&
                  a.runToUser == b.runToUser && a.glyphs.elementsEqual(b.glyphs, by: {
                      $0.id == $1.id && $0.position == $1.position && $0.advance == $1.advance && $0.transform == $1.transform
                  })
              }) else { throw SVGError.invalidGeometry }
        self.text = text
        self.geometry = geometry
    }
}

/**
 * @brief 表示 SVG `text-anchor` 属性的水平/行内对齐锚点模式。
 */
public enum SVGTextAnchor: Sendable {
    /// @brief 文本起点对齐至定位基准点（`start`）。
    case start
    /// @brief 文本中点对齐至定位基准点（`middle`）。
    case middle
    /// @brief 文本终点对齐至定位基准点（`end`）。
    case end
}

/**
 * @brief 描述文本中单个字符位置上的显式定位坐标、偏移量及旋转角。
 */
public struct SVGTextPlacement: Sendable {
    /// @brief 该定位条目所作用的源文本范围。
    public let point: GraphicsCore.TextRange
    /// @brief 分别表示可选的绝对横坐标 `x`、绝对纵坐标 `y`、相对横偏移 `dx`、相对纵偏移 `dy` 以及旋转弧度 `radians`。
    public let x, y, dx, dy, radians: Double?
}

/**
 * @brief 传递给 `SVGTextProvider` 的完整文本排版请求描述。
 */
public struct SVGTextRequest: Sendable {
    /// @brief 供包内文本渲染器使用的字体匹配请求。
    package let font: FontRequest
    /// @brief 待排版的文本范围。
    public let input: GraphicsCore.TextRange
    /// @brief 应用于该文本块的 CSS 计算样式。
    public let style: CSSComputedStyle
    /// @brief 逐字符或逐段的显式定位与旋转指令列表。
    public let positions: [SVGTextPlacement]
    /// @brief 相对于默认基线的基线偏移量。
    public let baseline: Double
    /// @brief 文本锚点对齐方式。
    public let anchor: SVGTextAnchor
    /// @brief 可选的 `<textPath>` 路径度量对象；非空时文本沿路径排布。
    public let path: PathMeasure?
    /// @brief 沿 `<textPath>` 路径排布时的起始距离偏移量。
    public let startOffset: Double
    var baselineShift: Double = 0
    var baselineTable: TextBaselineTable? = nil
    var closedPathAnchor: SVGTextAnchor? = nil
    var usesPathChord = false
    var fontSizeAdjust: Double?
    var lengthAdjustments: ArraySlice<TextLengthAdjustment>? = nil
}

/**
 * @brief 唯一标识场景中的一个 SVG 元素实例（支持区分经由 `<use>` 复用的不同实例）。
 */
public struct SVGInstance: Hashable, Sendable {
    /// @brief 元素所属文档的来源标识 `source` 以及节点在文档中的路径键 `node`。
    public let source, node: String
    /// @brief 到达当前实例所经过的 `<use>` 元素调用链节点键列表。
    public let useChain: [String]
}

/**
 * @brief 表示针对场景执行点击/指针命中测试后返回的命中结果。
 */
public struct SVGHit: Sendable {
    /// @brief 被命中的最顶层 SVG 元素实例标识。
    public let instance: SVGInstance
    /// @brief 若命中元素位于 `<a>` 超链接内，则为解析出的目标链接地址；否则为 `nil`。
    public let link: String?
    /// @brief 若命中目标为文本元素，则附带精确的文本字符/光标命中信息；否则为 `nil`。
    public let text: TextHit?
}

/**
 * @brief 描述场景中用于无障碍（Accessibility）树暴露的语义节点信息。
 */
public struct SVGAccessibleNode: Sendable {
    /// @brief 对应的 SVG 元素实例标识。
    public let instance: SVGInstance
    /// @brief 无障碍可读标签文本 `label` 与语义角色名 `role`。
    public let label, role: String
    /// @brief 该节点在场景坐标系中的外接边界矩形。
    public let bounds: Rect2D
}

/**
 * @brief 表示场景图层组可应用的 SVG 滤镜原语操作。
 */
public enum SVGFilter: Sendable {
    /// @brief 高斯模糊滤镜，指定水平与垂直方向的标准差 `(x, y)`。
    case blur(x: Double, y: Double)
    /// @brief 平移偏移滤镜，指定二维位移向量。
    case offset(Point2D)
    /// @brief 4×5 颜色矩阵变换滤镜，数组包含 20 个矩阵系数。
    case colorMatrix([Double])
    /// @brief 图像混合滤镜，指定参考输入缓冲索引 `input` 与混合模式名称 `mode`。
    case blend(input: Int, mode: String)
}

/**
 * @brief 表示 SVG 遮罩（`mask-type`）计算遮罩透明度所采用的通道模式。
 */
public enum SVGMaskMode: Sendable {
    /// @brief 直接使用遮罩内容的 Alpha 通道值（`alpha`）。
    case alpha
    /// @brief 根据遮罩内容的 RGB 亮度与 Alpha 计算遮罩权重（`luminance`）。
    case luminance
}

@_spi(MVG) public enum SVGChannelFunction: Sendable {
    case identity
    case table([Double], discrete: Bool)
    case linear(Double, Double)
    case gamma(Double, Double, Double)
}

@_spi(MVG) public enum SVGCompositeOperator: String, Sendable {
    case over, `in`, out, atop, xor, arithmetic
}

// The second input is carried by SVGFilter.blend. Both operands can refer
// to saved results, including the same surface with different alpha views.
@_spi(MVG) public struct SVGComposite: Sendable {
    public let source: Int
    public let sourceAlpha, backdropAlpha: Bool
    public let area: Rect2D?
    public let operation: SVGCompositeOperator
    public let coefficients: SIMD4<Double>
    // A coverage-preserving filter copy may already include this crop.
    public internal(set) var inputCrop: Rect2D? = nil
}

@_spi(MVG) public struct SVGLighting: Sendable {
    public enum Light: Sendable {
        case distant(SIMD3<Double>)
        case point(SIMD3<Double>)
        case spot(position: SIMD3<Double>, direction: SIMD3<Double>, exponent: Double, cone: Double)
    }

    public let light: Light
    public let color: ColorValue
    public let surfaceScale, constant: Double
    public let exponent: Double?
    public let kernel: Size2D?
    public let area: Rect2D?

    // Specular shading with a positioned light combines the normal with a vector
    // in user space. Express the default one-pixel Sobel step in those same units.
    public var usesUserSpaceNormalByDefault: Bool {
        switch light {
        case .point, .spot: exponent != nil
        case .distant: false
        }
    }
}

@_spi(MVG) public struct SVGConvolution: Sendable {
    public enum Edge: UInt32, Sendable {
        case duplicate = 0, wrap = 1, none = 2
    }
    public let order, target: SIMD2<Int>
    public let weights: [Double]
    public let bias: Double
    public let edge: Edge
    public let preserveAlpha: Bool
    public let unitLength: Size2D?
    public internal(set) var area: Rect2D?
}

@_spi(MVG) public struct SVGTile: Sendable {
    public let input, output: Rect2D
}

@_spi(MVG) public struct SVGDisplacement: Sendable {
    public let source: Int
    public let sourceAlpha, mapAlpha: Bool
    public let scale: SIMD2<Double>
    // RGBA component indices for the x and y displacements.
    public let channels: SIMD2<Int>
    public let area: Rect2D
}

@_spi(MVG) public struct SVGTurbulence: Sendable {
    public let table: [UInt32]
    public let gradientX, gradientY: [SIMD4<Float>]
    public let frequency, origin: SIMD2<Double>
    public let stitchOrigin, period: SIMD2<Int32>
    public let octaves: Int
    public let fractal: Bool
    public let area: Rect2D
}

// Indices refer to compiled steps, including any retained SourceGraphic.
@_spi(MVG) public struct SVGFilterOptions: Sendable {
    // A drop shadow uses the retained result as foreground, unlike feBlend.
    public internal(set) var foregroundInputs: Set<Int> = []
    // Slot zero may retain the original source for later reads.
    public internal(set) var retainsSourceGraphic = false
    // Zero-offset slots may select an earlier immutable surface.
    public internal(set) var references: [Int: Int] = [:]
    // An input definition is rasterized in the filter's coordinate space.
    public internal(set) var inputDefinitions: [Int: SVGInstance] = [:]
    // An image may narrow the input crop to its primitive subregion.
    public internal(set) var inputCropRegions: [Int: Rect2D] = [:]
    // Some inputs already have coverage or apply their own later crop.
    public internal(set) var inputsWithDeferredCrop: Set<Int> = []
    public internal(set) var outputIsCropped = false
    // Morphology shares the two-axis radius payload with blur.
    public internal(set) var morphologyDilates: [Int: Bool] = [:]
    public internal(set) var turbulence: [Int: SVGTurbulence] = [:]
    // Exact solid ink in one cell, before any offscreen rasterization.
    var tiledFlood: (ink: Rect2D, tile: SVGTile)?
    public internal(set) var tiles: [Int: SVGTile] = [:]
    // Distinguish real zero translations from synthetic filter input slots.
    public internal(set) var authoredZeroOffsets: Set<Int> = []
    // Authored offsets in a tile graph move raster cells before repetition.
    public internal(set) var pixelAlignedOffsets: Set<Int> = []
    public internal(set) var convolutions: [Int: SVGConvolution] = [:]
    public internal(set) var displacements: [Int: SVGDisplacement] = [:]
    public internal(set) var lighting: [Int: SVGLighting] = [:]
    public internal(set) var transfers: [Int: [SVGChannelFunction]] = [:]
    public internal(set) var composites: [Int: SVGComposite] = [:]
    public internal(set) var cssFunctions = false
    public internal(set) var sRGBSteps: Set<Int> = []
    public internal(set) var floodAreas: [Int: Rect2D] = [:]

    public func inputClip(at index: Int, in region: Rect2D) -> Rect2D? {
        inputsWithDeferredCrop.contains(index) ? nil : inputCropRegions[index] ?? region
    }

    public func sourceClip(in region: Rect2D) -> Rect2D? {
        // A first feImage may replace the visual source instead of adding an input definition.
        inputDefinitions[0] == nil ? inputClip(at: 0, in: region) : region
    }
}

// CSS compositing is distinct from the filter graph's feBlend primitive.
@_spi(MVG) public enum SVGGroupBlend: String, Sendable {
    case normal, multiply, screen, overlay, darken, lighten
    case colorDodge = "color-dodge", colorBurn = "color-burn"
    case hardLight = "hard-light", softLight = "soft-light"
    case difference, exclusion, hue, saturation, color, luminosity
}

/**
 * @brief 描述需要隔离合成的渲染图层组参数，包括不透明度、裁剪、遮罩、滤镜与作用区域。
 */
public struct SVGGroup: Sendable {
    /// @brief 图层组的整体不透明度（范围 `0...1`）。
    public let opacity: Double
    /// @brief 可选的裁剪路径定义实例 `clip` 与遮罩定义实例 `mask`。
    public let clip, mask: SVGInstance?
    /// @brief 遮罩生效时的通道计算模式。
    public let maskMode: SVGMaskMode
    @_spi(MVG) public internal(set) var filterOptions = SVGFilterOptions()
    @_spi(MVG) public internal(set) var linearLuminance = false
    @_spi(MVG) public internal(set) var linearSourceOver = false
    @_spi(MVG) public internal(set) var blend: SVGGroupBlend = .normal
    /// @brief 依次应用于图层组输出的滤镜原语列表。
    public let filters: [SVGFilter]
    /// @brief 图层组及滤镜计算的裁剪/效果区域矩形。
    public let region: Rect2D
}

/**
 * @brief 表示扁平化 SVG 场景显示列表中的单条绘制与状态控制命令。
 */
public enum SVGCommand: Sendable {
    /// @brief 压入指定元素实例及其局部到父级的仿射变换矩阵。
    case push(SVGInstance, Affine2D)
    /// @brief 弹出最近一次 `push` 压入的元素实例与变换状态。
    case pop
    /// @brief 开启一个隔离合成图层组，应用指定的透明度、裁剪、遮罩与滤镜配置。
    case beginGroup(SVGGroup)
    /// @brief 结束当前隔离合成图层组并将其结果合成至下层画布。
    case endGroup
    /// @brief 使用指定画笔绘制矢量路径，`nonScalingStroke` 为 `true` 时描边宽度不受缩放影响。
    case path([PathElement2D], paint: Paint, nonScalingStroke: Bool)
    /// @brief 使用图样平铺填充路径区域，指定填充规则 `rule`、图样内容实例 `content`、单元格矩形 `tile` 与到用户空间的变换 `toUser`。
    case pattern([PathElement2D], rule: FillRule, content: SVGInstance, tile: Rect2D, toUser: Affine2D)
    /// @brief 使用指定画笔绘制已排版的文本字形布局。
    case glyphs(SVGTextLayout, paint: Paint)
    /// @brief 在指定目标矩形区域内绘制由 `ImageID` 标识的位图图像。
    case image(ImageID, frame: Rect2D)
}
