/**
 * @file LayoutStyleSupport.swift
 * @brief 将排版层支持的 CSS 属性校验、简写展开与视口尺寸解析接入章节样式系统。
 */

@_spi(Parsing) import CSS
import EBookStyles
import Foundation
import GraphicsCore

extension EBookCSS {
    /**
     * @brief 解析指定元素对应的 CSS 背景图层配置。
     *
     * @param element 目标章节元素。
     * @return 解析完成的背景配置对象。
     */
    func backgrounds(for element: EBookChapter.Element) -> EBookCSSBackground {
        backgrounds(for: element) { style, resolve in
            EBookCSSBackground(style: style, resolve: resolve)
        }
    }
}

/**
 * @brief 排版层的章节样式支持协议。
 *
 * 继承自 `ChapterStyleSupport`，通过默认扩展提供 Flex、Grid、边框、圆角、
 * 背景、阴影、裁切与 SVG 属性的解析与校验能力。
 */
public protocol LayoutStyleSupport: ChapterStyleSupport {}

/// @brief 排版层额外纳入保留与处理的 CSS 属性名集合（含 Flex、Grid、边框与圆角属性）。
private let layoutProperties = EBookFlexLayout.properties.union(EBookGridLayout.properties)
    .union(["font", "list-style-type", "list-style", "padding-inline-start", "margin-block", "text-transform", "text-decoration-style", "text-decoration-color", "text-decoration-thickness", "text-underline-offset"])
    .union(EBookBoxBorder.properties).union(EBookBoxCorners.properties)

public extension LayoutStyleSupport {
    /// @brief 排版层需要保留的扩展 CSS 属性集合。
    static var additionalProperties: Set<String> { layoutProperties }

    /**
     * @brief 解析章节固定版面或内嵌 SVG 的参考视口尺寸。
     *
     * @param chapter 目标章节模型。
     * @param embeddedSVG 是否按内嵌 SVG 模式解析尺寸。
     * @return 解析得到的视口尺寸；无法确定时返回 `nil`。
     */
    static func viewport(_ chapter: EBookChapter, embeddedSVG: Bool) -> Size2D? {
        EBookFixedPage.dimensions(chapter, viewport: .init(width: 1024, height: 768), embeddedSVG: embeddedSVG)
            .map { Size2D(width: $0.width, height: $0.height) }
    }

    /**
     * @brief 为 `<object>` 图像资源探测构造校验闭包。
     *
     * @param publication 当前章节所属的资源提供者。
     * @return 若 `publication` 遵循 `LayoutPublication`，返回判断资源是否可作为 `<object>` 图像的闭包；否则返回 `nil`。
     */
    static func objectImageProbe(_ publication: any ChapterResources) -> ((EBookReference) -> Bool)? {
        guard let book = publication as? any LayoutPublication else { return nil }
        return EBookSVGResources(publication: book).supportsObjectImage
    }

    /**
     * @brief 判断 SVG/CSS 路径数据字符串的长度是否在允许范围内。
     *
     * @param value 待校验的路径字符串。
     * @return 符合长度限制时返回 `true`。
     */
    static func supportsPathSize(_ value: String) -> Bool { EBookFixedPage.supportsPathDataSize(value) }

    /**
     * @brief 判断给定的路径字符串能否被解析为有效路径。
     *
     * @param value 待校验的 SVG/CSS 路径字符串。
     * @return 能成功解析为路径时返回 `true`。
     */
    static func supportsPath(_ value: String) -> Bool { EBookFixedPage.path(value) != nil }

    /**
     * @brief 判断给定的 `paint-order` 属性值是否受支持。
     *
     * @param value CSS/SVG `paint-order` 属性值。
     * @return 可解析为合法绘制顺序时返回 `true`。
     */
    static func supportsPaintOrder(_ value: String) -> Bool { EBookFixedPage.Vector.PaintOperation.order(value) != nil }

    /**
     * @brief 判断给定的 SVG `pointer-events` 属性值是否受支持。
     *
     * @param value SVG `pointer-events` 属性值。
     * @return 匹配受支持的枚举值时返回 `true`。
     */
    static func supportsPointerEvents(_ value: String) -> Bool { EBookFixedPage.SVGPointerEvents(rawValue: value) != nil }

    /**
     * @brief 判断 `object-fit` 或 `object-position` 的属性值是否合法。
     *
     * @param value 待校验的属性值。
     * @param property CSS 属性名（`"object-fit"` 或 `"object-position"`）。
     * @return 属性值受支持时返回 `true`。
     */
    static func supportsObjectPlacement(_ value: String, property: String) -> Bool {
        if property == "object-fit" { return EBookFixedPage.ObjectFit(rawValue: value.lowercased()) != nil }
        return EBookMaskImage.Position.parse(value, forBasicShape: true) != nil
    }

    /**
     * @brief 判断 `box-shadow` 属性值是否受支持。
     *
     * @param value 待校验的阴影声明值。
     * @return 语法有效且受支持时返回 `true`。
     */
    static func supportsShadow(_ value: String) -> Bool { EBookBoxShadow.supports(value) }

    /**
     * @brief 判断指定的背景相关属性及其值是否受支持。
     *
     * @param property 背景相关 CSS 属性名。
     * @param value 待校验的属性值。
     * @return 属性值有效且受支持时返回 `true`。
     */
    static func supportsBackground(_ property: String, _ value: String) -> Bool { EBookCSSBackground.supports(property, value) }

    /**
     * @brief 判断图像采样渲染提示（如 `image-rendering`）的值是否受支持。
     *
     * @param value 待校验的属性值。
     * @return 属性值受支持时返回 `true`。
     */
    static func supportsSampling(_ value: String) -> Bool { EBookImageSampling.accepts(value) }

    /**
     * @brief 校验并规范化 `clip-path` 等裁切声明值。
     *
     * @param value 原始 CSS 裁切属性值。
     * @return 规范化后的声明字符串；不受支持时返回 `nil`。
     */
    static func clipValue(_ value: String) -> String? { EBookSVGClips.declarationValue(value) }

    /**
     * @brief 判断给定属性名是否属于 Flexbox 布局属性。
     *
     * @param property CSS 属性名。
     * @return 属于 Flex 属性集合时返回 `true`。
     */
    static func isFlexProperty(_ property: String) -> Bool { EBookFlexLayout.properties.contains(property) }

    /**
     * @brief 判断给定属性名是否为排版层需展开的 CSS 简写属性。
     *
     * @param property CSS 属性名。
     * @return 属于字体、文字装饰、边框、Flex 或 Grid 简写属性时返回 `true`。
     */
    static func isShorthand(_ property: String) -> Bool {
        property == "list-style" || property == "margin-block" || property == "font" || property == "text-decoration" || property == "padding" || EBookBoxBorder.isShorthand(property) || EBookFlexLayout.shorthands.contains(property)
            || EBookGridLayout.shorthands.contains(property)
    }

    /**
     * @brief 将排版层支持的 CSS 简写属性展开为对应的长写属性字典。
     *
     * 支持 Flex、Grid、`inset`、`margin`、`padding`、`mask`、`marker`、`border-radius`、
     * `background` 以及各类 `border` 简写属性。
     *
     * @param property CSS 简写属性名。
     * @param value 原始声明值。
     * @param pending 当前值是否包含尚未求值的延迟表达式（如 `var()`）。
     * @return 展开后的长写属性键值对；若声明无效则返回空字典，非简写属性则返回原键值对。
     */
    static func expand(_ property: String, value: String, pending: Bool) -> [String: String] {
        if EBookFlexLayout.shorthands.contains(property) {
            return EBookFlexLayout.abbreviation(property, value: value, pending: pending)
        }
        if EBookGridLayout.shorthands.contains(property) {
            return EBookGridLayout.abbreviation(property, value: value, pending: pending)
        }
        switch property {
        case "list-style":
            guard pending || ["none", "disc", "circle", "square", "decimal", "decimal-leading-zero"].contains(value.lowercased()) else { return [:] }
            return ["list-style-type": value]
        case "margin-block":
            let words = EBookCSS.words(in: value[...]).map { String($0) }
            guard pending || (1...2).contains(words.count) && words.allSatisfy({ EBookCSSMeasurement($0) != nil }) else { return [:] }
            return ["margin-block-start": pending ? value : words[0], "margin-block-end": pending ? value : words[words.count - 1]]
        case "font", "text-decoration":
            return CSSSyntax.typographyDeclarations(property, value: value, pending: pending)
        case "inset", "margin", "padding":
            let sides = EBookBoxBorder.Side.allCases.map { property == "inset" ? $0.rawValue : "\(property)-\($0.rawValue)" }
            if pending { return Dictionary(uniqueKeysWithValues: sides.map { ($0, value) }) }
            let insets = EBookCSS.words(in: value[...]).map { $0.lowercased() }
            if insets.count == 1, ["inherit", "initial", "unset", "revert", "revert-layer"].contains(insets[0]) {
                return Dictionary(uniqueKeysWithValues: sides.map { ($0, insets[0]) })
            }
            guard (1...4).contains(insets.count),
                  insets.allSatisfy({
                      ($0 == "auto" && property != "padding") ||
                          EBookCSSMeasurement($0, nonnegative: property == "padding", allowsViewportUnits: true) != nil
                  }) else { return [:] }
            return Dictionary(uniqueKeysWithValues: zip(sides, EBookBoxCorners.expand(insets)))
        case "mask":
            return EBookSVGMasks.shorthand(value)
                ?? ["mask-image": value, "mask-mode": "match-source", "mask-composite": "add", "mask-position": "0% 0%",
                    "mask-size": "auto", "mask-repeat": "repeat", "mask-origin": "border-box", "mask-clip": "border-box"]
        case "marker":
            return Dictionary(uniqueKeysWithValues: EBookSVGMarkers.properties.map { ($0, value) })
        case "border-radius":
            return EBookBoxCorners.declarations(value)
        case "background":
            return EBookCSSBackground.declarations(value)
        default:
            return EBookBoxBorder.expand(property, value: value) ?? [property: value]
        }
    }
}

extension EBookChapter {
    var layoutPageSize: Size2D? { fixedPageSize.map { Size2D(width: $0.width, height: $0.height) } }
}

extension EBookCSS {
    static func drawingBlendMode(_ value: String?) -> BookBlend? {
        blendMode(value)?.drawingMode
    }
}

package extension EBookCSS.BlendMode {
    var drawingMode: BookBlend {
        switch self {
        case .normal: return .normal
        case .multiply: return .multiply
        case .screen: return .screen
        case .overlay: return .overlay
        case .darken: return .darken
        case .lighten: return .lighten
        case .colorDodge: return .colorDodge
        case .colorBurn: return .colorBurn
        case .hardLight: return .hardLight
        case .softLight: return .softLight
        case .difference: return .difference
        case .exclusion: return .exclusion
        case .hue: return .hue
        case .saturation: return .saturation
        case .color: return .color
        case .luminosity: return .luminosity
        case .plusLighter: return .plusLighter
        }
    }
}
