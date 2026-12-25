/**
 * @file Paint.swift
 * @brief 定义图像标识、图案、资源错误、填充与描边样式、渐变色标、画刷及组合绘制属性。
 */

/**
 * @brief 在特定资源作用域内唯一标识某个版本图像资源的键结构。
 */
public struct ImageID: Hashable, Sendable {
    /// @brief 图像所属资源作用域的 128 位标识。
    public let scope: SIMD2<UInt64>
    /// @brief 作用域内非空的逻辑资源键名。
    public let key: String
    /// @brief 图像资源内容修订版本号，用于区分更新与陈旧引用。
    public let revision: UInt64

    /**
     * @brief 使用作用域、逻辑键名和修订版本号初始化图像标识。
     *
     * @param scope 资源作用域标识。
     * @param key 非空资源键字符串。
     * @param revision 资源内容修订号。
     * @throws ResourceError.invalid 当 `key` 为空字符串时抛出。
     */
    public init(scope: SIMD2<UInt64>, key: String, revision: UInt64) throws {
        guard !key.isEmpty else { throw ResourceError.invalid }
        self.scope = scope
        self.key = key
        self.revision = revision
    }
}

/**
 * @brief 表示基于图像瓦片平铺的图案填充定义。
 */
public struct Pattern: Sendable {
    /// @brief 用作平铺瓦片的图像资源标识。
    public let tile: ImageID
    /// @brief 平铺步进周期尺寸，宽与高均须大于 `0`。
    public let step: Size2D
    /// @brief 从图案空间映射到用户坐标空间的可逆二维仿射变换。
    public let toUser: Affine2D

    /**
     * @brief 初始化图案定义并校验步进尺寸与变换矩阵可逆性。
     *
     * @param tile 平铺瓦片图像标识。
     * @param step 平铺周期尺寸，宽与高均必须有限且严格大于 `0`。
     * @param toUser 图案空间到用户空间的仿射变换，必须可逆。
     * @throws GraphicsValueError.nonFinite 当步进尺寸或变换包含非有限值时抛出。
     * @throws GraphicsValueError.outOfRange 当步进宽或高不大于 `0` 时抛出。
     * @throws GraphicsValueError.singular 当 `toUser` 矩阵奇异不可逆时抛出。
     */
    public init(tile: ImageID, step: Size2D, toUser: Affine2D) throws {
        try step.validate()
        guard step.width > 0, step.height > 0 else { throw GraphicsValueError.outOfRange }
        _ = try Geometry64.inverse(toUser)
        self.tile = tile
        self.step = step
        self.toUser = toUser
    }
}

/**
 * @brief 表示图形资源解析、校验与预算控制过程中可能抛出的错误类型。
 */
public enum ResourceError: Error {
    /// @brief 请求的资源标识在当前资源表中不存在。
    case missing
    /// @brief 资源标识所属的作用域与当前上下文作用域不匹配。
    case wrongScope
    /// @brief 同名逻辑键已存在，但请求的修订版本号已过期或不一致。
    case stale
    /// @brief 资源字节、参数、结构或一致性校验未通过。
    case invalid
    /// @brief 资源字节占用、数量或计算工作量超出配置上限。
    case limitExceeded
    /// @brief 遇到当前实现不支持的资源格式或特性子集。
    case unsupported
}

/**
 * @brief 表示路径内部区域的填充判定规则。
 */
public enum FillRule: Sendable {
    /// @brief 非零环绕数规则（Non-Zero Winding Rule）。
    case nonZero
    /// @brief 奇偶交点计数规则（Even-Odd Rule）。
    case evenOdd
}

/**
 * @brief 表示开放路径描边端点的线帽样式。
 */
public enum LineCap: Sendable {
    /// @brief 平齐线帽，描边在端点处垂直截断。
    case butt
    /// @brief 圆形线帽，在端点外延伸半径为半线宽的半圆。
    case round
    /// @brief 方形线帽，在端点外延伸长度为半线宽的矩形。
    case square
}

/**
 * @brief 表示路径拐角处的描边连接样式。
 */
public enum LineJoin: Sendable {
    /// @brief 尖角连接，超出 `miterLimit` 时退化为斜切。
    case miter
    /// @brief 圆弧连接。
    case round
    /// @brief 斜切连接。
    case bevel
}

/// Joins whose outlines must be expanded before rasterization.
@_spi(Rendering) public enum StrokeOutlineJoin: Sendable {
    case arcs
    case miterClip(limit: Double)
}

/**
 * @brief 描述路径描边的线宽、拐角、起止线帽以及归一化后的虚线样式。
 */
public struct StrokeStyle: Sendable {
    /// @brief 分别表示线宽 `width`、尖角比率上限 `miterLimit` 以及归一化到 `[0, period)` 的虚线相位偏移 `phase`。
    public let width, miterLimit, phase: Double
    /// @brief 路径拐角连接样式。
    public let join: LineJoin
    /// @brief 分别表示路径起点线帽 `startCap` 与终点线帽 `endCap`。
    public let startCap, endCap: LineCap
    /// @brief 虚线交替实/空段长度数组；若输入长度为奇数则自动翻倍拼接为偶数长度。
    public let dash: [Double]
    @_spi(Rendering) public private(set) var outlineJoin: StrokeOutlineJoin?

    /**
     * @brief 初始化描边样式并规范化虚线序列与相位偏移。
     *
     * @param width 描边线宽，必须有限且大于 `0`。
     * @param join 拐角连接样式，默认为 `.miter`。
     * @param startCap 起始端点线帽样式，默认为 `.butt`。
     * @param endCap 结束端点线帽样式，默认为 `.butt`。
     * @param miterLimit 尖角长度与半线宽之比上限，必须有限且大于等于 `1`，默认为 `4`。
     * @param dash 虚线段长度数组，各项须非负有限，非空时总周期须大于 `0`，默认为空数组（实线）。
     * @param phase 虚线起始相位偏移，必须有限，默认为 `0`。
     * @throws GraphicsValueError.nonFinite 当任意数值或虚线周期非有限时抛出。
     * @throws GraphicsValueError.outOfRange 当线宽、尖角限制或虚线数组取值非法时抛出。
     */
    public init(width: Double, join: LineJoin = .miter, startCap: LineCap = .butt,
        endCap: LineCap = .butt, miterLimit: Double = 4, dash: [Double] = [],
        phase: Double = 0) throws {
        try requireFinite(width, miterLimit, phase)
        guard width > 0, miterLimit >= 1 else { throw GraphicsValueError.outOfRange }
        var period = 0.0
        for segment in dash {
            try requireFinite(segment)
            guard segment >= 0 else { throw GraphicsValueError.outOfRange }
            period += segment
        }
        let odd = !dash.count.isMultiple(of: 2)
        if odd { period *= 2 }
        try requireFinite(period)
        guard dash.isEmpty || period > 0 else { throw GraphicsValueError.outOfRange }
        let remainder = dash.isEmpty ? 0 : phase.truncatingRemainder(dividingBy: period)
        let offset = remainder < 0 ? remainder + period : remainder
        self.phase = offset == period || offset == 0 ? 0 : offset
        self.dash = odd ? dash + dash : dash
        self.width = width
        self.join = join
        self.startCap = startCap
        self.endCap = endCap
        self.miterLimit = miterLimit
    }

    @_spi(Rendering) public init(width: Double, outlineJoin: StrokeOutlineJoin?, join: LineJoin = .miter, startCap: LineCap = .butt,
        endCap: LineCap = .butt, miterLimit: Double = 4, dash: [Double] = [], phase: Double = 0) throws {
        try self.init(width: width, join: join, startCap: startCap, endCap: endCap,
                      miterLimit: miterLimit, dash: dash, phase: phase)
        if case .miterClip(let limit) = outlineJoin {
            try requireFinite(limit)
            guard limit >= 0 else { throw GraphicsValueError.outOfRange }
        }
        self.outlineJoin = outlineJoin
    }
}

/**
 * @brief 表示渐变参数超出 `[0, 1]` 范围时的延展填充模式。
 */
public enum SpreadMode: Sendable {
    /// @brief 使用首尾色标颜色向外延伸填充。
    case pad
    /// @brief 周期性重复渐变序列。
    case repeatPattern
    /// @brief 以镜像翻转方式交替延展渐变序列。
    case reflect
}

/**
 * @brief 表示渐变上指定位置偏移处的单个颜色停靠点。
 */
public struct ColorStop: Sendable {
    /// @brief 色标在渐变轴上的归一化位置，取值范围 `[0, 1]`。
    public let offset: Double
    /// @brief 该停靠点对应的颜色值。
    public let color: ColorValue

    /**
     * @brief 使用归一化偏移量和颜色值初始化渐变色标。
     *
     * @param offset 渐变位置偏移，必须有限且位于 `[0, 1]` 范围内。
     * @param color 该色标处的颜色值。
     * @throws GraphicsValueError.nonFinite 当 `offset` 非有限时抛出。
     * @throws GraphicsValueError.outOfRange 当 `offset` 超出 `[0, 1]` 区间时抛出。
     */
    public init(offset: Double, color: ColorValue) throws {
        try requireFinite(offset)
        guard (0...1).contains(offset) else { throw GraphicsValueError.outOfRange }
        self.offset = offset
        self.color = color
    }
}

/**
 * @brief 共享渐变定义。构造 Paint 时统一校验几何、色标、插值空间和变换。
 */
public struct Gradient: Sendable {
    public enum Geometry: Sendable {
        /// @brief 从 `start` 到 `end` 的线性渐变几何。
        case linear(start: Point2D, end: Point2D)
        /// @brief 以结束圆 `(center, radius)` 和焦点圆 `(focus, focalRadius)` 定义的双圆径向渐变几何。
        case radial(center: Point2D, radius: Double, focus: Point2D, focalRadius: Double)
        /// @brief 围绕中心点 `center` 从 `startRadians` 扫描至 `endRadians` 的角度（锥形）渐变几何。
        case sweep(center: Point2D, startRadians: Double, endRadians: Double)
    }

    public let geometry: Geometry
    public let stops: [ColorStop]
    public let interpolation: ColorSpace
    public let spread: SpreadMode
    public let toUser: Affine2D

    public init(geometry: Geometry, stops: [ColorStop], interpolation: ColorSpace,
                spread: SpreadMode, toUser: Affine2D) {
        self.geometry = geometry
        self.stops = stops
        self.interpolation = interpolation
        self.spread = spread
        self.toUser = toUser
    }
}

/**
 * @brief 表示用于填充或描边的着色源（画刷）类型。
 */
public enum Brush: Sendable {
    /// @brief 固定 sRGB 实心纯色画刷。
    case solid(SRGBA)
    /// @brief 指定色彩空间的通用纯色画刷。
    case color(ColorValue)
    /// @brief 带有图像空间到用户空间变换的位图图像画刷。
    case image(ImageID, toUser: Affine2D)
    /// @brief 平铺图案画刷。
    case pattern(Pattern)
    /// @brief 包含几何定义、色标列表、插值色彩空间、延展模式和坐标变换的渐变画刷。
    case gradient(Gradient)
}

/**
 * @brief 封装图形元素的完整绘制属性，包括可选的填充画刷、填充规则以及成对出现的描边画刷与描边样式。
 */
public struct Paint: Sendable {
    /// @brief 可选的填充画刷。
    public let fill: Brush?
    /// @brief 填充区域所使用的环绕判定规则。
    public let rule: FillRule
    /// @brief 可选的描边画刷，必须与 `style` 同时为空或同时非空。
    public let stroke: Brush?
    /// @brief 可选的描边样式，必须与 `stroke` 同时为空或同时非空。
    public let style: StrokeStyle?

    /**
     * @brief 初始化绘制属性并校验填充/描边配置完整性与内部画刷合法性。
     *
     * @param fill 可选填充画刷；与 `stroke` 不可同时为 `nil`。
     * @param rule 填充判定规则，默认为 `.nonZero`。
     * @param stroke 可选描边画刷，默认为 `nil`。
     * @param style 可选描边样式，默认为 `nil`，其非空状态必须与 `stroke` 一致。
     * @throws GraphicsValueError 当填充与描边全为空、描边画刷与样式不成对，或画刷几何/变换/色标非法时抛出。
     * @throws ResourceError 当渐变插值色彩空间中的 ICC 配置文件无效或不受支持时抛出。
     */
    public init(fill: Brush?, rule: FillRule = .nonZero, stroke: Brush? = nil,
        style: StrokeStyle? = nil) throws {
        guard fill != nil || stroke != nil, (stroke == nil) == (style == nil) else {
            throw GraphicsValueError.outOfRange
        }
        try fill?.validate()
        try stroke?.validate()
        self.fill = fill
        self.rule = rule
        self.stroke = stroke
        self.style = style
    }
}

/**
 * @brief 为 `Brush` 提供内部几何参数、色标顺序与变换可逆性校验。
 */
private extension Brush {
    /**
     * @brief 校验当前画刷包含的变换矩阵、渐变色标单调性、插值色彩空间以及渐变几何约束。
     *
     * @throws GraphicsValueError 当变换不可逆、渐变色标少于 2 个或未按非降序排列、或渐变几何退化/越界时抛出。
     * @throws ResourceError 当渐变插值色彩空间的 ICC 配置文件校验失败时抛出。
     */
    func validate() throws {
        switch self {
        case .solid, .color, .pattern: break
        case .image(_, let transform):
            _ = try Geometry64.inverse(transform)
        case .gradient(let gradient):
            let stops = gradient.stops
            guard stops.count >= 2 else { throw GraphicsValueError.outOfRange }
            for i in stops.indices.dropFirst() where stops[i].offset < stops[i - 1].offset {
                throw GraphicsValueError.outOfRange
            }
            try gradient.interpolation.validate()
            _ = try Geometry64.inverse(gradient.toUser)
            switch gradient.geometry {
            case let .linear(start, end):
                try requireFinite(end.x - start.x, end.y - start.y)
                guard start != end else { throw GraphicsValueError.outOfRange }
            case let .radial(center, radius, focus, focalRadius):
                try center.validate()
                try focus.validate()
                try requireFinite(radius, focalRadius)
                guard radius > 0, focalRadius >= 0 else { throw GraphicsValueError.outOfRange }
            case let .sweep(center, start, end):
                try center.validate()
                try requireFinite(end - start)
                guard start != end else { throw GraphicsValueError.outOfRange }
            }
        }
    }
}
