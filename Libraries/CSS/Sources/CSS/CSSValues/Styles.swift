/**
 * @file Styles.swift
 * @brief 定义字体、背景、边框与文本装饰值类型及简写属性展开路由和默认值表。
 */

import GraphicsCore

/**
 * @brief 表示解析完成的 CSS 字体请求及可选显式行高。
 */
public struct CSSFont: Sendable {
    /// @brief 面向排版与字体匹配的底层字体请求描述符。
    public let request: FontRequest
    /// @brief 解析后的绝对行高（点/像素）；当 `line-height` 为 `normal` 时为 `nil`。
    public let lineHeight: Double?
}

/**
 * @brief 表示待求值的 CSS 渐变图像描述（线性、径向或锥形）。
 */
public struct CSSGradient: Sendable {
    /// @brief 是否为 `repeating-*` 重复渐变。
    public let repeating: Bool
    /// @brief 去除 `repeating-` 前缀后的规范化渐变函数名。
    let function: String
    /// @brief 渐变函数括号内的原始参数正文。
    let body: String
}

/**
 * @brief 表示背景图层使用的 CSS 图像来源。
 */
public enum CSSImage: Sendable {
    /// @brief CSS 渐变图像。
    case gradient(CSSGradient)
    /// @brief 外部或相对 URL 图像引用及其来源基准地址。
    case url(reference: String, base: String)
}

/**
 * @brief 表示 CSS 盒模型中的参考区域盒类型。
 */
public enum CSSBox: Sendable {
    /// @brief 边框盒（`border-box`）。
    case border
    /// @brief 内边距盒（`padding-box`）。
    case padding
    /// @brief 内容盒（`content-box`）。
    case content
}

/**
 * @brief 表示背景图像在单个坐标轴上的平铺重复模式。
 */
public enum CSSRepeat: Sendable {
    /// @brief 不重复（`no-repeat`）。
    case none
    /// @brief 紧密平铺（`repeat`）。
    case tile
    /// @brief 缩放图像以整数次铺满区域（`round`）。
    case round
    /// @brief 均匀留白以整数次排列图像（`space`）。
    case space
}

/**
 * @brief 表示单个解析后的 CSS 背景图层配置。
 */
public struct CSSBackgroundLayer: Sendable {
    /// @brief 该图层绘制的图像或渐变。
    public let image: CSSImage
    /// @brief 背景定位参考盒（`origin`）与裁切参考盒（`clip`）。
    public let origin, clip: CSSBox
    /// @brief 水平方向（`horizontal`）与垂直方向（`vertical`）平铺模式。
    public let horizontal, vertical: CSSRepeat
    /// @brief 图层背景定位描述。
    let position: BackgroundPosition
    /// @brief 图层背景尺寸描述。
    let size: BackgroundSize
}

/**
 * @brief 表示元素的完整背景样式（底色及按绘制顺序排列的图层列表）。
 */
public struct CSSBackground: Sendable {
    /// @brief 背景底色（`background-color`）。
    public let color: CSSColor
    /// @brief 按 CSS 声明顺序排列的非 `none` 背景图像图层。
    public let layers: [CSSBackgroundLayer]
}

/**
 * @brief 表示 CSS 边框线型（`border-*-style`）。
 */
public enum CSSLineStyle: Sendable {
    /// @brief 无边框（`none`）。
    case none
    /// @brief 隐藏边框（`hidden`）。
    case hidden
    /// @brief 实线边框（`solid`）。
    case solid
    /// @brief 双线边框（`double`）。
    case double
    /// @brief 点线边框（`dotted`）。
    case dotted
    /// @brief 虚线边框（`dashed`）。
    case dashed
    /// @brief 凹槽立体边框（`groove`）。
    case groove
    /// @brief 凸脊立体边框（`ridge`）。
    case ridge
    /// @brief 内嵌立体边框（`inset`）。
    case inset
    /// @brief 外凸立体边框（`outset`）。
    case outset
}

/**
 * @brief 表示单条边框的宽度、颜色与线型。
 */
public struct CSSBorderEdge: Sendable {
    /// @brief 边框宽度。
    public let width: CSSLength
    /// @brief 边框颜色。
    public let color: CSSColor
    /// @brief 边框线型。
    public let style: CSSLineStyle
}

/**
 * @brief 表示元素的四条边框及四个角的圆角长度配置。
 */
public struct CSSBorder: Sendable {
    /// @brief 上（`top`）、右（`right`）、下（`bottom`）、左（`left`）四条边框。
    public let top, right, bottom, left: CSSBorderEdge
    /// @brief 顺时针排列的四角水平与垂直圆角半径长度对。
    let corners: [(CSSLength, CSSLength)]
}

/**
 * @brief 表示文本装饰线的绘制位置类别。
 */
public enum CSSDecorationLine: Hashable, Sendable {
    /// @brief 下划线（`underline`）。
    case underline
    /// @brief 上划线（`overline`）。
    case overline
    /// @brief 删除线（`line-through`）。
    case lineThrough
}

/**
 * @brief 表示文本装饰线的线条样式。
 */
public enum CSSDecorationStyle: Sendable {
    /// @brief 单实线（`solid`）。
    case solid
    /// @brief 双实线（`double`）。
    case double
    /// @brief 点线（`dotted`）。
    case dotted
    /// @brief 虚线（`dashed`）。
    case dashed
    /// @brief 波浪线（`wavy`）。
    case wavy
}

/**
 * @brief 表示单层解析完成的文本装饰样式。
 */
public struct CSSTextDecoration: Sendable {
    /// @brief 启用的装饰线位置集合。
    public let lines: Set<CSSDecorationLine>
    /// @brief 装饰线线条样式。
    public let style: CSSDecorationStyle
    /// @brief 装饰线颜色。
    public let color: CSSColor
    /// @brief 可选装饰线粗细（`thickness`）与下划线偏移量（`offset`）。
    public let thickness, offset: CSSLength?
}

extension CSSLengthContext {
    /**
     * @brief 基于当前上下文派生新的长度求值上下文，覆盖百分比基准与可选 `em` 基准。
     *
     * @param basis 新的百分比参照基准值。
     * @param em 可选的新 `em` 字号基准；为 `nil` 时沿用当前上下文的 `em`。
     * @return 新的 `CSSLengthContext` 实例。
     * @throws CSSError 当新基准参数无效（如非有限或负值）时抛出。
     */
    func relative(to basis: Double, em: Double? = nil) throws -> Self {
        try Self(basis: basis, em: em ?? self.em, rem: rem, ex: ex, ch: ch, viewport: viewport,
                 cap: cap, ic: ic, lh: lh, rlh: rlh, verticalInlineAxis: verticalInlineAxis)
    }
}

extension CSSColor {
    /**
     * @brief 从单个 CSS 颜色词法构造 `CSSColor`。
     *
     * @param token 颜色词法字符串（支持 `currentColor` 及各类 CSS 颜色语法）。
     */
    init?(_ token: String) {
        if CSSColorParser.isCurrent(token) { self = .currentColor }
        else if let value = CSSColorParser.resolve(token)?.color { self = value }
        else { return nil }
    }
}

extension CSSComputedStyle {
    /**
     * @brief 查询指定计算属性的原始词法字符串，缺失时回退至默认初始值。
     *
     * @param key CSS 属性名。
     * @return 属性词法文本；既未声明又无默认项时返回空字符串。
     */
    func token(_ key: String) -> String {
        self[key]?.tokens ?? CSSSyntax.defaults[key] ?? ""
    }

    /**
     * @brief 查询并解析必需的颜色属性，未声明时使用给定回退词法。
     *
     * @param key CSS 颜色属性名。
     * @param fallback 属性未声明时使用的默认颜色词法，默认为 `"currentColor"`。
     * @return 解析后的 `CSSColor`。
     * @throws CSSError 当词法无法解析为合法 CSS 颜色时抛出。
     */
    func requiredColor(_ key: String, fallback: String = "currentColor") throws -> CSSColor {
        let value = self[key]?.tokens ?? fallback
        guard let color = CSSColor(value) else { throw CSSError.unsupported(value) }
        return color
    }
}

extension CSSSyntax {
    /// @brief 盒模型四条边的标准顺序（上、右、下、左）。
    static let sides = ["top", "right", "bottom", "left"]
    /// @brief 单条边框的三个组成属性后缀（宽度、线型、颜色）。
    static let borderParts = ["width", "style", "color"]
    /// @brief 汇总背景、字体、文本装饰与边框各长写属性的默认初始值表。
    static let defaults: [String: String] = {
        var result = backgroundInitial
        result.merge(fontInitial) { a, _ in a }
        result.merge(decorationInitial) { a, _ in a }
        result["text-underline-offset"] = "auto"
        for key in corners { result[key] = "0px" }
        for side in sides {
            result["border-\(side)-width"] = "medium"
            result["border-\(side)-style"] = "none"
            result["border-\(side)-color"] = "currentColor"
        }
        return result
    }()

    /// @brief 各受支持 CSS 简写属性名到其对应长写属性列表的映射表。
    static let shorthandKeys: [String: [String]] = {
        var keys = ["background": Array(backgroundInitial.keys), "font": Array(fontInitial.keys),
                    "text-decoration": Array(decorationInitial.keys), "border-radius": corners]
        for part in borderParts { keys["border-\(part)"] = sides.map { "border-\($0)-\(part)" } }
        for side in sides { keys["border-\(side)"] = borderParts.map { "border-\(side)-\($0)" } }
        keys["border"] = sides.flatMap { side in borderParts.map { "border-\(side)-\($0)" } }
        return keys
    }()

    /**
     * @brief 按属性名分派并将受支持的 CSS 简写声明展开为长写属性字典。
     *
     * @param key 简写属性名（如 `border-radius`、`background`、`font`、`text-decoration` 或 `border*`）。
     * @param value 简写属性值字符串。
     * @return 展开后的长写属性映射表；不受支持或语法非法时返回空字典。
     */
    static func longhands(_ key: String, _ value: String, svg: Bool = false) -> [String: String] {
        switch key {
        case "border-radius": return radiusDeclarations(value)
        case "background":
            return backgroundDeclarations(value, acceptsPosition: { BackgroundPosition($0) != nil }, image: isImage)
        case "font": return fontDeclarations(value, svg: svg)
        case "text-decoration": return decorationDeclarations(value)
        default: return borderDeclarations(key, value: value) ?? [:]
        }
    }

    /**
     * @brief 判断给定字符串是否为合法 CSS 颜色（含 `currentColor`）。
     *
     * @param value 待检测的颜色词法字符串。
     * @return 合法时返回 `true`，否则返回 `false`。
     */
    static func isColor(_ value: String) -> Bool {
        CSSColorParser.isCurrent(value) || CSSColorParser.resolve(value) != nil
    }

    /**
     * @brief 展开排版类简写属性（`font` 或 `text-decoration`），并在待定或全局关键字状态下透传原值。
     *
     * @param key 属性名（仅接受 `font` 或 `text-decoration`）。
     * @param value 属性值字符串。
     * @param pending 是否包含待替换的自定义属性（如 `var(...)`）而需延迟求值。
     * @return 展开或透传后的长写属性映射表；非排版简写或语法非法时返回空字典。
     */
    public static func typographyDeclarations(_ key: String, value: String, pending: Bool) -> [String: String] {
        guard key == "font" || key == "text-decoration", let targets = shorthandKeys[key] else { return [:] }
        if pending || wide(value) { return Dictionary(uniqueKeysWithValues: targets.map { ($0, value) }) }
        return longhands(key, value)
    }

    /// @brief 所有边框简写属性（不含 `border-radius`）到对应长写属性列表的映射表。
    public static let borderKeys = shorthandKeys.filter { $0.key.hasPrefix("border") && $0.key != "border-radius" }

    /**
     * @brief 判断给定属性值是否为 CSS 全局级联关键字（`inherit`/`initial`/`unset`/`revert`/`revert-layer`）。
     *
     * @param value 待检测的属性值字符串。
     * @return 属于 CSS 全局关键字时返回 `true`，否则返回 `false`。
     */
    static func wide(_ value: String) -> Bool {
        ["inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased())
    }
}
