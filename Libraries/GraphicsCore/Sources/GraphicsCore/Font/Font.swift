/**
 * @file Font.swift
 * @brief 定义字体标识、描述符、度量信息、字形位图以及字体提供者、资源和回退匹配协议。
 */

/**
 * @brief 表示字体注册、解析、字形查询与文本塑形过程中可能抛出的错误类型。
 */
public enum FontError: Error {
    /// @brief 字体数据、描述符、度量参数、特性标签或位图规格不合法。
    case invalidResource
    /// @brief 字体标识所属作用域与当前提供者或资源集合的作用域不匹配。
    case wrongScope
    /// @brief 指定字体中不存在请求的字形编号或对应字形数据。
    case missingGlyph
    /// @brief 文本运行段数据无效或与输入文本不一致。
    case invalidRun
    /// @brief 遇到当前字体后端不支持的字体格式、特性或渲染方式。
    case unsupported
    /// @brief 字形位图缓冲区大小或资源规模超出允许上限。
    case limitExceeded
}

/**
 * @brief 在特定资源作用域内唯一标识一个已注册或已解析字体实例的标识符。
 */
public struct FontID: Hashable, Sendable {
    /// @brief 字体所属的资源作用域 128 位标识。
    public let scope: SIMD2<UInt64>
    /// @brief 作用域内具体的字体实例 128 位标识。
    public let instance: SIMD2<UInt64>

    /**
     * @brief 使用作用域与实例标识初始化字体 ID。
     *
     * @param scope 字体所属资源作用域标识。
     * @param instance 字体实例唯一标识。
     */
    public init(scope: SIMD2<UInt64>, instance: SIMD2<UInt64>) {
        self.scope = scope; self.instance = instance
    }
}

/**
 * @brief 描述字体匹配所需的字族列表、字面名称、字重、字宽及可变字体轴参数。
 */
public struct FontDescriptor: Sendable {
    /// @brief 按优先级排列的非空字体族名称列表。
    public let families: [String]
    /// @brief 可选的具体字面名称；若提供则不能为空字符串。
    public let face: String?
    /// @brief 分别表示字重 `weight`（范围 `1...1000`）与字宽缩放因子 `width`（必须有限且大于 0）。
    public let weight, width: Double
    /// @brief 可变字体轴映射表，键为 4 字节可打印 ASCII 标签，值为有限浮点轴数值。
    public let variations: [String: Double]

    /**
     * @brief 初始化字体描述符并校验各字段合法性。
     *
     * @param families 非空字族名称数组，每个元素均不能为空字符串。
     * @param face 可选字面名称，默认为 `nil`。
     * @param weight 字重值，取值范围 `[1, 1000]`，默认为 `400`。
     * @param width 字宽比例，必须有限且大于 `0`，默认为 `1`。
     * @param variations 可变字体轴字典，键须为 4 字符 ASCII 标签且值为有限数，默认为空字典。
     * @throws FontError.invalidResource 当任意参数违反合法性约束时抛出。
     */
    public init(families: [String], face: String? = nil, weight: Double = 400,
        width: Double = 1, variations: [String: Double] = [:]) throws {
        guard !families.isEmpty, families.allSatisfy({ !$0.isEmpty }), face?.isEmpty != true,
              (1...1000).contains(weight), width.isFinite, width > 0,
              variations.allSatisfy({ validTag($0.key) && $0.value.isFinite }) else {
            throw FontError.invalidResource
        }
        self.families = families
        self.face = face
        self.weight = weight
        self.width = width
        self.variations = variations
    }
}

/**
 * @brief 描述字体的标准设计单位与纵向排版度量参数。
 */
public struct FontMetrics: Sendable {
    /// @brief 每个 em 方框对应的设计单位数，必须大于 `0`。
    public let unitsPerEm: Int
    /// @brief 分别表示上伸部高度 `ascent`、下伸部深度 `descent`（均非负）以及行间距 `leading`。
    public let ascent, descent, leading: Double
    /// @brief 分别表示可选的大写字母高度 `capHeight` 与小写 x 高度 `xHeight`。
    public let capHeight, xHeight: Double?

    /**
     * @brief 初始化字体度量信息并校验数值合法性。
     *
     * @param unitsPerEm 每 em 的设计单位数，必须大于 `0`。
     * @param ascent 上伸部高度，必须有限且大于等于 `0`。
     * @param descent 下伸部深度，必须有限且大于等于 `0`。
     * @param leading 额外行间距，必须为有限值。
     * @param capHeight 可选大写字母高度，若提供则必须为有限值。
     * @param xHeight 可选小写 x 高度，若提供则必须为有限值。
     * @throws FontError.invalidResource 当任意度量值为非有限数或超出有效范围时抛出。
     */
    public init(unitsPerEm: Int, ascent: Double, descent: Double, leading: Double,
        capHeight: Double?, xHeight: Double?) throws {
        guard unitsPerEm > 0, ascent >= 0, descent >= 0,
              [ascent, descent, leading, capHeight ?? 0, xHeight ?? 0].allSatisfy(\.isFinite)
        else { throw FontError.invalidResource }
        self.unitsPerEm = unitsPerEm
        self.ascent = ascent
        self.descent = descent
        self.leading = leading
        self.capHeight = capHeight
        self.xHeight = xHeight
    }
}

/**
 * @brief 表示一个已解析的具体字面，绑定其字体标识与排版度量。
 */
public struct FontFace: Sendable {
    /// @brief 字面对应的唯一字体标识。
    public let id: FontID
    /// @brief 该字面的排版度量数据。
    public let metrics: FontMetrics
    @_spi(FontTables) public let baselines: OpenTypeBaselines?

    /**
     * @brief 使用字体标识和度量数据初始化字面对象。
     *
     * @param id 字体的唯一标识。
     * @param metrics 字体排版度量信息。
     */
    public init(id: FontID, metrics: FontMetrics) { self.init(id: id, metrics: metrics, baselines: nil) }

    @_spi(FontTables) public init(id: FontID, metrics: FontMetrics, baselines: OpenTypeBaselines?) {
        self.id = id
        self.metrics = metrics
        self.baselines = baselines
    }
}

/**
 * @brief 表示光栅化字形位图的像素存储格式。
 */
public enum GlyphImageFormat: Sendable {
    /// @brief 每像素 1 字节的 8 位单通道透明度蒙版格式。
    case alpha8
    /// @brief 每像素 4 字节的预乘 Alpha 8 位 sRGBA 彩色位图格式。
    case premultipliedSRGBA8
}

/**
 * @brief 封装单个光栅化字形的像素数据及其在 em 坐标系下的边界框。
 */
public struct GlyphImage: Sendable {
    /// @brief 字形位图的像素格式。
    public let format: GlyphImageFormat
    /// @brief 分别表示位图的像素宽度 `width` 与像素高度 `height`。
    public let width, height: Int
    /// @brief 按紧凑行步长排列的原始像素字节数组。
    public let bytes: [UInt8]
    /// @brief 字形图像在 em 单位坐标系中的覆盖矩形范围。
    public let emBounds: Rect2D

    /**
     * @brief 初始化字形位图并校验尺寸、内存上限及字节长度一致性。
     *
     * @param format 像素存储格式。
     * @param width 位图宽度（像素），必须大于 `0`。
     * @param height 位图高度（像素），必须大于 `0`。
     * @param bytes 原始像素字节数组，长度必须等于 `width * stride * height`。
     * @param emBounds 字形在 em 空间中的有限正面积边界框。
     * @throws FontError.invalidResource 当尺寸、边界框无效或字节长度不匹配时抛出。
     * @throws FontError.limitExceeded 当位图总字节数超过 64 MiB 上限时抛出。
     */
    public init(format: GlyphImageFormat, width: Int, height: Int,
        bytes: [UInt8], emBounds: Rect2D) throws {
        let stride = format == .alpha8 ? 1 : 4
        guard width > 0, height > 0, emBounds.origin.x.isFinite, emBounds.origin.y.isFinite,
              emBounds.size.width.isFinite, emBounds.size.height.isFinite,
              emBounds.size.width > 0, emBounds.size.height > 0 else { throw FontError.invalidResource }
        guard width <= (64 * 1024 * 1024) / stride / height else { throw FontError.limitExceeded }
        guard bytes.count == width * stride * height else { throw FontError.invalidResource }
        self.format = format
        self.width = width
        self.height = height
        self.bytes = bytes
        self.emBounds = emBounds
    }
}

/**
 * @brief 渲染期间可并发读取的字体资源集合，提供字体度量、字形轮廓和位图。
 */
public protocol FontResources: Sendable {
    /// @brief 可供查询的全部字体标识。
    var fonts: Set<FontID> { get }

    /**
     * @brief 查询指定字体标识对应的字面信息。
     *
     * @param id 目标字体标识。
     * @return 对应的字面结构。
     * @throws 当字体不在资源集合中或作用域不匹配时抛出错误。
     */
    func face(_ id: FontID) throws -> FontFace

    /**
     * @brief 提取指定字体中某字形的矢量路径轮廓。
     *
     * @param glyph 目标字形编号。
     * @param font 所属字体标识。
     * @return 字形矢量路径元素数组；若字形仅含位图或为空轮廓则返回 `nil`。
     * @throws 当字体或字形缺失、作用域错误或轮廓提取失败时抛出错误。
     */
    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]?

    /**
     * @brief 按给定像素字号光栅化指定字体中的字形位图。
     *
     * @param glyph 目标字形编号。
     * @param font 所属字体标识。
     * @param pixelsPerEm 每 em 对应的像素尺寸。
     * @return 光栅化后的字形位图。
     * @throws 当字体或字形缺失、参数非法或光栅化失败时抛出错误。
     */
    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage
}

/**
 * @brief 字体注册、解析与资源冻结服务协议，同时支持文本字体回退匹配。
 */
public protocol FontProvider: FontFallback {
    /// @brief 该字体提供者所绑定的资源作用域标识。
    var scope: SIMD2<UInt64> { get }

    /**
     * @brief 注册原始字体文件字节数据中的指定字面。
     *
     * @param bytes 字体文件的原始二进制字节。
     * @param faceIndex 字体集合（如 TTC）中的字面索引。
     * @return 新注册字体在当前作用域下的唯一标识。
     * @throws 当字体数据无效、索引越界或超出资源限制时抛出错误。
     */
    func register(bytes: [UInt8], faceIndex: Int) throws -> FontID

    /**
     * @brief 根据字体请求解析最匹配的具体字面。
     *
     * @param request 字体匹配请求。
     * @return 解析得到的字面对象。
     * @throws 当无法匹配合适字体或请求非法时抛出错误。
     */
    func resolve(_ request: FontRequest) throws -> FontFace

    /**
     * @brief 将指定集合内的字体冻结为可安全并发读取的资源集合。
     *
     * @param ids 需要冻结的字体标识集合。
     * @return 包含所选字体的不可变字体资源。
     * @throws 当集合中包含未知或跨作用域字体标识时抛出错误。
     */
    func freeze(_ ids: Set<FontID>) throws -> any FontResources
}

/**
 * @brief 表示 OpenType 字体排版特性开关与参数集合。
 */
public struct FontFeatures: Sendable {
    /// @brief 特性标签到非负整数参数值的映射表，键为 4 字节可打印 ASCII 标签。
    public let values: [String: Int]

    /**
     * @brief 初始化字体特性配置并校验所有标签与参数值。
     *
     * @param values 特性标签及对应非负整数值的字典。
     * @throws FontError.invalidResource 当存在非法标签格式或负数值时抛出。
     */
    public init(_ values: [String: Int]) throws {
        guard values.allSatisfy({ validTag($0.key) && $0.value >= 0 }) else {
            throw FontError.invalidResource
        }
        self.values = values
    }
}

/**
 * @brief 表示字体的字形倾斜风格。
 */
public enum FontStyle: Sendable {
    /// @brief 常规直立字形。
    case normal
    /// @brief 真正的意大利斜体字形。
    case italic
    /// @brief 按指定角度（单位：度）倾斜的仿斜体字形。
    case oblique(degrees: Double)
}

/**
 * @brief 封装完整的字体解析与文本排版请求参数。
 */
public struct FontRequest: Sendable {
    /// @brief 字体族、字重、字宽及可变轴描述符。
    public let descriptor: FontDescriptor
    /// @brief 请求的字号大小，必须有限且大于 `0`。
    public let size: Double
    /// @brief 字形倾斜风格（常规、斜体或指定角度倾斜）。
    public let style: FontStyle
    /// @brief 分别表示可选的 BCP 47 语言标签 `language` 与 4 字符 ISO 15924 文字脚本标签 `script`。
    public let language, script: String?
    /// @brief 启用的 OpenType 排版特性集合。
    public let features: FontFeatures
    /// @brief 目标排版书写方向（横排或竖排）。
    public let orientation: WritingOrientation

    /**
     * @brief 初始化字体请求并校验字号、语言、脚本和倾斜角度的合法性。
     *
     * @param descriptor 字体基础描述符。
     * @param size 字体大小，必须有限且大于 `0`。
     * @param style 字体倾斜风格；若为 `.oblique`，其角度必须为有限数。
     * @param language 可选语言标签，若提供则不能为空字符串。
     * @param script 可选脚本标签，若提供则必须为有效的 4 字符 ASCII 标签。
     * @param features OpenType 字体特性集合。
     * @param orientation 书写方向。
     * @throws FontError.invalidResource 当任意字段校验失败时抛出。
     */
    public init(descriptor: FontDescriptor, size: Double, style: FontStyle, language: String?,
        script: String?, features: FontFeatures, orientation: WritingOrientation) throws {
        guard size.isFinite, size > 0, language?.isEmpty != true, script.map(validTag) != false
        else { throw FontError.invalidResource }
        if case let .oblique(degrees) = style, !degrees.isFinite { throw FontError.invalidResource }
        self.descriptor = descriptor
        self.size = size
        self.style = style
        self.language = language
        self.script = script
        self.features = features
        self.orientation = orientation
    }
}

/**
 * @brief 表示字体回退匹配后某个文本区间所对应的具体字面。
 */
public struct FontMatch: Sendable {
    /// @brief 匹配覆盖的文本字节或标量范围。
    public let range: TextRange
    /// @brief 为该文本区间选定的字面。
    public let face: FontFace

    /**
     * @brief 使用文本区间和对应字面初始化字体匹配项。
     *
     * @param range 覆盖的文本区间。
     * @param face 选定的字面对象。
     */
    public init(range: TextRange, face: FontFace) { self.range = range; self.face = face }
}

/**
 * @brief 字体回退匹配协议，负责将文本片段拆分并匹配到可覆盖对应字符的字面序列。
 */
public protocol FontFallback: Sendable {
    /**
     * @brief 对给定文本范围执行字体匹配与回退拆分。
     *
     * @param input 需要进行字体匹配的文本区间。
     * @param request 期望的字体样式、字号与语言等请求参数。
     * @return 按文本顺序覆盖输入的字面匹配列表。
     * @throws 当匹配或字体解析过程中发生错误时抛出。
     */
    func match(_ input: TextRange, request: FontRequest) throws -> [FontMatch]
}

/**
 * @brief 校验字符串是否为有效的 4 字节可打印 ASCII 标签（OpenType 轴、特性或脚本标签）。
 *
 * @param tag 待校验的标签字符串。
 * @return 若 UTF-8 字节长度恰好为 4 且每字节均在 `32...126` 范围内则返回 `true`，否则返回 `false`。
 */
private func validTag(_ tag: String) -> Bool {
    tag.utf8.count == 4 && tag.utf8.allSatisfy { (32...126).contains($0) }
}
