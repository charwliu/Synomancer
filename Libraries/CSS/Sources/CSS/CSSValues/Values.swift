/**
 * @file Values.swift
 * @brief 定义 CSS 值解析错误、颜色与长度值类型、长度求值上下文以及计算样式容器。
 */

import GraphicsCore

/**
 * @brief 表示 CSS 值解析与求值阶段可能抛出的错误类型。
 */
public enum CSSError: Error {
    /// @brief 图层、色标或输入规模超过安全上限。
    case limitExceeded
    /// @brief 求值环境参数无效（如非有限值或非法负尺寸）。
    case invalidEnvironment
    /// @brief 遇到当前实现不支持的语法、函数或属性取值。
    case unsupported(String)
}

/**
 * @brief 表示解析后的 CSS 颜色值。
 */
public enum CSSColor: Sendable {
    /// @brief 动态继承当前元素前景色的 `currentColor` 关键字。
    case currentColor
    /// @brief 具体的已解析颜色值。
    case value(ColorValue)
}

/**
 * @brief 为相对长度单位、百分比与视口单位求值提供环境基准参数。
 */
public struct CSSLengthContext: Sendable {
    /// @brief 百分比单位的参照基准值；为 `nil` 时表示当前语境不支持百分比。
    public let basis: Double?
    /// @brief 字体相关相对单位基准：`em`、根字号 `rem`、x 高度 `ex` 与字符宽度 `ch`。
    public let em, rem, ex, ch: Double
    let cap, ic, lh, rlh: Double?
    /// @brief 视口尺寸，用于计算 `vw`/`vh`/`vmin`/`vmax` 等视口单位。
    public let viewport: Size2D
    let verticalInlineAxis: Bool

    /**
     * @brief 校验并构造 CSS 长度求值上下文。
     *
     * @param basis 可选的百分比参照基准值（若提供则须为有限值）。
     * @param em 当前元素 `em` 基准（须为有限非负数）。
     * @param rem 根元素 `rem` 基准（须为有限非负数）。
     * @param ex 当前字体 `ex` 基准（须为有限非负数）。
     * @param ch 当前字体 `ch` 基准（须为有限非负数）。
     * @param viewport 视口宽高尺寸（宽、高均须为有限非负数）。
     * @throws CSSError 当任一参数非有限或小于 0 时抛出 `.invalidEnvironment`。
     */
    public init(basis: Double?, em: Double, rem: Double, ex: Double, ch: Double,
                viewport: Size2D) throws {
        try self.init(basis: basis, em: em, rem: rem, ex: ex, ch: ch, viewport: viewport,
                      cap: nil, ic: nil, lh: nil, rlh: nil)
    }

    @_spi(Values) public init(basis: Double?, em: Double, rem: Double, ex: Double, ch: Double,
                             viewport: Size2D, verticalInlineAxis: Bool) throws {
        try self.init(basis: basis, em: em, rem: rem, ex: ex, ch: ch, viewport: viewport,
                      cap: nil, ic: nil, lh: nil, rlh: nil, verticalInlineAxis: verticalInlineAxis)
    }

    @_spi(Values) public init(basis: Double?, em: Double, rem: Double, ex: Double, ch: Double,
                             viewport: Size2D, cap: Double?, ic: Double?, lh: Double?, rlh: Double?,
                             verticalInlineAxis: Bool = false) throws {
        guard basis?.isFinite != false,
              [em, rem, ex, ch, viewport.width, viewport.height, cap ?? 0, ic ?? 0, lh ?? 0, rlh ?? 0]
                .allSatisfy({ $0.isFinite && $0 >= 0 })
        else { throw CSSError.invalidEnvironment }
        self.basis = basis
        self.em = em
        self.rem = rem
        self.ex = ex
        self.ch = ch
        self.viewport = viewport
        self.verticalInlineAxis = verticalInlineAxis
        self.cap = cap
        self.ic = ic
        self.lh = lh
        self.rlh = rlh
    }
}

/**
 * @brief 表示已通过语法校验、可按上下文延迟求值的 CSS 长度表达式。
 */
public struct CSSLength: Sendable {
    /// @brief 底层解析后的 CSS 数值/数学表达式。
    private let expression: CSSNumeric

    /**
     * @brief 从 CSS 长度词法字符串构造长度表达式（支持视口单位）。
     *
     * @param tokens CSS 长度词法文本。
     */
    init?(_ tokens: String) {
        guard let expression = CSSNumeric(tokens, allowsViewportUnits: true) else { return nil }
        self.expression = expression
    }

    /**
     * @brief 在给定长度上下文中求值该长度表达式。
     *
     * @param context CSS 长度单位求值上下文。
     * @return 求值后的像素/点数值。
     * @throws CSSError 当表达式包含当前上下文缺失的基准或求值溢出时抛出。
     */
    public func resolve(in context: CSSLengthContext) throws -> Double {
        try expression.resolve(in: context)
    }
}

/**
 * @brief 保存级联、简写展开与继承完成后的元素计算样式词法集合。
 */
public struct CSSComputedStyle: Sendable {
    /// @brief 属性名到 `(词法值, 声明来源基准 URL)` 的映射表。
    let values: [String: (tokens: String, source: String)]

    /// @brief 记录由父元素继承而来的属性名集合，用于区分本元素显式声明与继承值。
    var inheritedKeys: Set<String> = []
    /// @brief 从祖先元素传播下来的文本装饰层原始词法列表。
    var ancestorDecorations: [[String: String]] = []

    /**
     * @brief 使用预计算的属性词法映射初始化计算样式容器。
     *
     * @param values 属性名到 `(tokens, source)` 的字典映射。
     */
    @_spi(Values) public init(values: [String: (tokens: String, source: String)]) {
        self.values = values
    }

    /**
     * @brief 按属性名查询对应的计算词法与来源基准（自定义属性 `--*` 区分大小写，标准属性自动小写化）。
     *
     * @param property CSS 属性名。
     * @return 对应的 `(tokens, source)` 元组；未声明时返回 `nil`。
     */
    public subscript(_ property: String) -> (tokens: String, source: String)? {
        values[property.hasPrefix("--") ? property : property.lowercased()]
    }

    @_spi(Values) public func inheritsProperty(_ property: String) -> Bool {
        inheritedKeys.contains(property)
    }

    /// Rebase URL tokens at document boundaries without dropping inherited
    /// custom properties, declaration sources or decoration layers.
    @_spi(Values) public func replacingTokens(_ replacements: [String: String]) -> Self {
        var updated = values
        for (key, tokens) in replacements {
            updated[key]?.tokens = tokens
        }
        var result = Self(values: updated)
        result.inheritedKeys = inheritedKeys
        result.ancestorDecorations = ancestorDecorations
        return result
    }

    /**
     * @brief 将指定属性的计算词法解析为 `CSSColor`。
     *
     * @param property CSS 颜色属性名。
     * @return 解析后的 `CSSColor`；未声明或无法识别为颜色时返回 `nil`。
     */
    public func color(_ property: String) -> CSSColor? {
        guard let tokens = self[property]?.tokens else { return nil }
        if CSSColorParser.isCurrent(tokens) { return .currentColor }
        return CSSColorParser.resolve(tokens)?.color
    }

    /**
     * @brief 将指定属性的计算词法解析为 `CSSLength`。
     *
     * @param property CSS 长度属性名。
     * @return 解析后的 `CSSLength`；未声明或语法非法时返回 `nil`。
     */
    public func length(_ property: String) -> CSSLength? {
        self[property].flatMap { CSSLength($0.tokens) }
    }
}
