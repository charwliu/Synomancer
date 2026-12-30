/**
 * @file Font.swift
 * @brief 提供 CSS 字体简写展开、可变字体轴解析与最终字体请求及行高计算。
 */

import Foundation
import GraphicsCore

extension CSSSyntax {
    static func writingOrientation(_ keyword: String) -> WritingOrientation? {
        switch keyword {
        case "horizontal-tb", "lr", "lr-tb", "rl", "rl-tb": .horizontal
        case "vertical-rl", "tb", "tb-rl": .verticalRightToLeft
        case "vertical-lr": .verticalLeftToRight
        default: nil
        }
    }

    static func invalidWritingMode(_ value: String) -> Bool {
        let keyword = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Preserve explicit errors for valid modes the shaper cannot lay out.
        return writingOrientation(keyword) == nil && keyword != "sideways-rl" && keyword != "sideways-lr"
            && !wide(keyword)
    }

    /// @brief `font` 简写重置的所有字体相关长写属性及其初始值映射表。
    static let fontInitial = ["font-size": "medium", "font-family": "serif", "font-style": "normal",
        "font-weight": "normal", "font-stretch": "normal", "font-variant": "normal", "line-height": "normal",
        "font-feature-settings": "normal", "font-variation-settings": "normal", "font-variant-ligatures": "normal",
        "font-kerning": "auto", "font-size-adjust": "none"]
    /// @brief `font-stretch` 关键字到字宽比例系数的映射表。
    static let widths = ["ultra-condensed": 0.5, "extra-condensed": 0.625, "condensed": 0.75,
        "semi-condensed": 0.875, "normal": 1, "semi-expanded": 1.125, "expanded": 1.25,
        "extra-expanded": 1.5, "ultra-expanded": 2]

    @_spi(Parsing) public static func fontWidth(_ value: String) -> Double? {
        if let width = widths[value.lowercased()] { return width }
        guard value.hasSuffix("%"), let percentage = Double(value.dropLast()),
              percentage.isFinite, percentage > 0 else { return nil }
        let width = percentage / 100
        return width > 0 ? width : nil
    }
    /// @brief `font-size` 绝对字号关键字到像素大小的映射表。
    static let sizes: [String: Double] = ["xx-small": 9, "x-small": 10, "small": 13, "medium": 16,
        "large": 18, "x-large": 24, "xx-large": 32, "xxx-large": 48]

    /**
     * @brief 将 `font` 简写声明展开为长写属性映射。
     *
     * 支持前置样式/变体/字重/字宽修饰符、字号、可选 `/ line-height` 以及必填的字体族列表。
     *
     * @param value `font` 简写属性值字符串。
     * @return 展开后的长写属性键值字典；语法无效时返回空字典。
     */
    static func fontDeclarations(_ value: String, svg: Bool = false) -> [String: String] {
        let parts = components(value[...], separatedBy: "/")
        guard (1...2).contains(parts.count) else { return [:] }
        var result = fontInitial
        var head = words(in: parts[0])[...]
        func isSize(_ token: String) -> Bool {
            let token = token.lowercased()
            if svg, let number = Double(token) { return number.isFinite && number >= 0 }
            return sizes[token] != nil || token == "larger" || token == "smaller" ||
                CSSNumeric(token, nonnegative: true, allowsViewportUnits: true) != nil
        }
        var modifiers = 0
        while let token = head.first?.lowercased() {
            if svg, Double(token) != nil, isSize(token) {
                // SVG also uses unitless sizes. Keep a leading number as
                // weight only when there is a separate size before the family.
                let following = head.dropFirst().drop(while: {
                    ["italic", "oblique", "small-caps", "normal"].contains($0.lowercased()) ||
                        widths[$0.lowercased()] != nil
                })
                if result["font-weight"] != "normal" || following.isEmpty ||
                    !isSize(String(following[following.startIndex])) || (parts.count == 1 && following.count == 1) {
                    break
                }
            }
            let key: String?
            if token == "italic" || token == "oblique" { key = "font-style" }
            else if token == "small-caps" { key = "font-variant" }
            else if token == "normal" { key = nil }
            else if widths[token] != nil { key = "font-stretch" }
            else if ["bold", "lighter", "bolder"].contains(token) || Double(token).map({ (1...1000).contains($0) }) == true {
                key = "font-weight"
            } else { break }
            guard modifiers < 4 else { return [:] }
            modifiers += 1
            if let key {
                guard result[key] == "normal" else { return [:] }
                result[key] = token
            }
            head = head.dropFirst()
        }
        guard let size = head.popFirst(), isSize(String(size)) else { return [:] }
        result["font-size"] = String(size)
        if parts.count == 2 {
            guard head.isEmpty else { return [:] }
            head = words(in: parts[1])[...]
            guard let height = head.popFirst(), height.lowercased() == "normal" ||
                    CSSNumeric(String(height), dimension: .number, nonnegative: true) != nil ||
                    CSSNumeric(String(height), nonnegative: true, allowsViewportUnits: true) != nil else { return [:] }
            result["line-height"] = String(height)
        }
        guard !head.isEmpty else { return [:] }
        result["font-family"] = head.joined(separator: " ")
        return result
    }

    /**
     * @brief 解析 `font-variation-settings` 声明为可变字体轴标签到数值的映射表。
     *
     * @param value `font-variation-settings` 属性值字符串（`normal` 或逗号分隔的 4 字节 ASCII 轴标签与数值）。
     * @return 轴标签到有限浮点数值的字典；值为 `normal` 时返回空字典。
     * @throws CSSError 当轴标签格式或数值非法时抛出。
     */
    static func variations(_ value: String) throws -> [String: Double] {
        if value.lowercased() == "normal" { return [:] }
        var axes: [String: Double] = [:]
        for item in components(value[...], separatedBy: ",") {
            guard let (tag, rest) = quotedCSSString(item.drop(while: \.isWhitespace)),
                  let n = Double(rest.trimmingCharacters(in: .whitespacesAndNewlines)), n.isFinite,
                  tag.utf8.count == 4, tag.utf8.allSatisfy({ (32...126).contains($0) })
            else { throw CSSError.unsupported(value) }
            axes[tag] = n
        }
        return axes
    }
}

extension CSSComputedStyle {
    @_spi(Values) public var verticalViewportInlineAxis: Bool {
        guard let keyword = self["writing-mode"]?.tokens.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        if let orientation = CSSSyntax.writingOrientation(keyword) { return orientation != .horizontal }
        return keyword == "sideways-rl" || keyword == "sideways-lr"
    }

    /**
     * @brief 结合父级字体请求与长度上下文计算当前元素的最终字体请求与可选行高。
     *
     * 依次解析字号、字重、字宽、斜体/倾斜角度、字体族、可变轴、OpenType 特性与书写方向，
     * 并依据 `line-height` 计算绝对行高（`normal` 时为 `nil`）。
     *
     * @param parent 父元素的 `FontRequest`，作为未声明或继承属性的基准。
     * @param context CSS 长度单位求值上下文。
     * @return 包含最终 `FontRequest` 与可选行高的 `CSSFont`。
     * @throws CSSError 当任意字体属性取值非法或不受支持时抛出。
     */
    public func font(parent: FontRequest, context: CSSLengthContext) throws -> CSSFont {
        try resolvedFont(parent: parent, context: context, svg: false, inheritedLineHeight: nil)
    }

    @_spi(Values) public func svgFont(parent: FontRequest, context: CSSLengthContext,
                                     inheritedLineHeight: Double?) throws -> CSSFont {
        try resolvedFont(parent: parent, context: context, svg: true, inheritedLineHeight: inheritedLineHeight)
    }

    private func resolvedFont(parent: FontRequest, context: CSSLengthContext, svg: Bool,
                              inheritedLineHeight: Double?, svgTextSize: Double? = nil) throws -> CSSFont {
        func local(_ key: String) -> String? { inheritedKeys.contains(key) ? nil : self[key]?.tokens }
        let base = parent.descriptor
        let size = try svgTextSize ?? resolvedFontSize(parent.size, context: context, svg: svg)
        var weight = base.weight, width = base.width, style = parent.style
        if let value = local("font-weight")?.lowercased() {
            switch value {
            case "normal": weight = 400
            case "bold": weight = 700
            case "bolder": weight = weight < 350 ? 400 : weight < 550 ? 700 : max(900, weight)
            case "lighter": weight = weight < 550 ? min(100, weight) : weight < 750 ? 400 : 700
            default: weight = Double(value) ?? .nan
            }
        }
        if let value = local("font-stretch") {
            guard let ratio = CSSSyntax.fontWidth(value) else { throw CSSError.unsupported(value) }
            width = ratio
        }
        if let value = local("font-style")?.lowercased() {
            switch value {
            case "normal": style = .normal
            case "italic": style = .italic
            case "oblique": style = .oblique(degrees: 14)
            default:
                let words = CSSSyntax.words(in: value[...])
                guard words.count == 2, words[0] == "oblique", let angle = CSSSyntax.gradientAngle(String(words[1])),
                      abs(angle) <= .pi / 2 else { throw CSSError.unsupported(value) }
                style = .oblique(degrees: angle * 180 / .pi)
            }
        }
        let family = local("font-family")
        let families = family.map(CSSSyntax.families) ?? base.families
        let axes = try local("font-variation-settings").map(CSSSyntax.variations) ?? base.variations
        guard !families.isEmpty, size > 0, size.isFinite, (1...1000).contains(weight), width > 0, width.isFinite
        else { throw CSSError.unsupported("font") }
        let descriptor = try FontDescriptor(families: families, face: family == nil ? base.face : nil,
            weight: weight, width: width, variations: axes)
        var features = local("font-feature-settings") == nil ? parent.features.values : [:]
        if let variant = local("font-variant")?.lowercased() {
            guard ["normal", "small-caps"].contains(variant) else { throw CSSError.unsupported(variant) }
            features["smcp"] = variant == "small-caps" ? 1 : nil
        }
        if local("font-variant-ligatures") != nil {
            // Reset inherited ligature switches before applying explicit OpenType overrides.
            for tag in CSSSyntax.ligatureTags.values.joined() { features[tag] = nil }
        }
        // Apply inherited kerning before the per-tag OpenType overrides.
        if let value = self["font-kerning"]?.tokens.lowercased(), ["auto", "normal", "none"].contains(value) {
            for tag in ["kern", "vkrn"] {
                features[tag] = value == "auto" ? nil : (value == "none" ? 0 : 1)
            }
        }
        for property in ["font-variant-ligatures", "font-feature-settings"] {
            guard let value = self[property]?.tokens else { continue }
            guard let parsed = CSSSyntax.fontFeatures(value, property: property) else { throw CSSError.unsupported(value) }
            features.merge(parsed) { _, new in new }
        }
        var orientation = parent.orientation
        if let mode = local("writing-mode") {
            let keyword = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let value = CSSSyntax.writingOrientation(keyword) else { throw CSSError.unsupported("writing-mode") }
            orientation = value
        }
        let request = try FontRequest(descriptor: descriptor, size: size, style: style,
            language: parent.language, script: parent.script, features: FontFeatures(features), orientation: orientation)
        var height: Double?
        if let value = self["line-height"]?.tokens.lowercased(), value != "normal" {
            if let multiplier = CSSNumeric(value, dimension: .number) {
                height = try multiplier.resolve(in: context) * size
            } else if svg, inheritedKeys.contains("line-height") {
                height = inheritedLineHeight
            } else if let length = CSSLength(value) {
                let basis = inheritedKeys.contains("line-height") ? parent.size : size
                height = try length.resolve(in: context.relative(to: basis, em: basis))
            } else { throw CSSError.unsupported(value) }
            if let height, !height.isFinite || height < 0 { throw CSSError.unsupported(value) }
        }
        return CSSFont(request: request, lineHeight: height)
    }

    @_spi(Values) public func svgTextFont(parent: FontRequest, inheritedSize: Double,
                                        context: CSSLengthContext) throws -> (request: FontRequest, size: Double) {
        let size = try resolvedFontSize(inheritedSize, context: context, svg: true)
        // A zero CSS size can have visible descendants with their own size.
        // Preserve its other font properties in a request that is never shaped.
        let font = try resolvedFont(parent: parent, context: context, svg: true, inheritedLineHeight: nil,
                                    svgTextSize: size == 0 ? parent.size : size)
        return (font.request, size)
    }

    private func resolvedFontSize(_ inherited: Double, context: CSSLengthContext, svg: Bool) throws -> Double {
        guard !inheritedKeys.contains("font-size"), let value = self["font-size"]?.tokens.lowercased()
        else { return inherited }
        if let absolute = CSSSyntax.sizes[value] { return absolute }
        if value == "larger" { return inherited * 1.2 }
        if value == "smaller" { return inherited / 1.2 }
        if svg, let absolute = Double(value) { return absolute }
        if let length = CSSLength(value) {
            return try length.resolve(in: context.relative(to: inherited, em: inherited))
        }
        throw CSSError.unsupported(value)
    }
}
