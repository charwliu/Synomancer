/**
 * @file EBookCSSBackground.swift
 * @brief 实现多图层 CSS 背景属性与 `background` 简写的解析、校验及平铺绘制。
 */

import EBookStyles
import CoreGraphics
import Foundation

/**
 * @brief 表示元素解析后的 CSS 多层背景定义与背景色裁切盒。
 */
struct EBookCSSBackground {
    /// @brief 复用遮罩图像定位模型的类型别名。
    private typealias Placement = EBookMaskImage
    /// @brief 背景参考盒（border-box / padding-box / content-box）类型别名。
    private typealias Box = Placement.Box

    /**
     * @brief 单个背景图层的图像内容来源。
     */
    enum Source {
        /// @brief 外部或内联图像资源引用。
        case image(EBookReference)
        /// @brief CSS 生成的渐变图像。
        case gradient(EBookCSSGradient)

        /// @brief 若来源为图像资源则返回其引用，否则返回 `nil`。
        var reference: EBookReference? {
            if case .image(let reference) = self { return reference }
            return nil
        }
    }

    /**
     * @brief 单项 `background-image` 声明的语法解析结果。
     */
    private enum Image {
        /// @brief 显式 `none` 无图像层。
        case none
        /// @brief 通过 `url(...)` 引用的图像地址。
        case url(String)
        /// @brief 通过渐变函数生成的图像。
        case gradient(EBookCSSGradient)

        /**
         * @brief 从单个逗号分隔的 `background-image` 子串解析图像来源。
         *
         * @param value 待解析的 CSS 图像值子串。
         * @return 语法不受支持时返回 `nil`。
         */
        init?(_ value: Substring) {
            if value.lowercased() == "none" {
                self = .none
            } else if let address = EBookCSS.address(in: value), address.rest.isEmpty {
                self = .url(address.url)
            } else if let result = EBookCSSGradient.function(in: value), result.rest.isEmpty {
                self = .gradient(result.gradient)
            } else { return nil }
        }
    }

    /**
     * @brief 单个已解析背景图层的来源、定位、附着方式与混合模式。
     */
    struct Layer {
        /// @brief 图层绘制内容（位图/SVG 引用或 CSS 渐变）。
        let source: Source
        /// @brief 图层的定位参考盒、裁切盒、位置、尺寸与重复方式。
        let placement: EBookMaskImage
        /// @brief 是否使用 `background-attachment: fixed` 相对页面视口固定。
        let fixedToPage: Bool
        /// @brief 图层合成使用的 Core Graphics 混合模式。
        let blendMode: CGBlendMode
    }

    /**
     * @brief 绑定了平铺几何与样式上下文的单层背景绘制指令。
     */
    struct Paint {
        /// @brief 图层图像或渐变来源。
        let source: Source
        /// @brief 计算完毕的平铺网格与裁切区域。
        let tiles: EBookMaskImage.Tiles
        /// @brief 渐变长度解析使用的 `em` 基准字号。
        let em: CGFloat
        /// @brief 渐变中解析 `currentcolor` 时使用的当前前景色。
        let currentColor: CGColor

        /**
         * @brief 将当前背景图层的全部可见平铺瓦片绘制到上下文中。
         *
         * @param context 目标 Core Graphics 绘制上下文。
         * @param limit 可选的像素绘制预算上限（最大钳制为 2,097,152 像素）。
         * @param drawImage 绘制位图或矢量引用图像的回调，依次传入资源引用、目标矩形、上下文和建议解码尺寸。
         */
        func draw(in context: CGContext, limit: Int?, drawImage: (EBookReference, CGRect, CGContext, CGFloat) -> Void) {
            let budget = min(limit ?? 2_097_152, 2_097_152)
            guard budget > 0 else { return }
            context.saveGState()
            defer { context.restoreGState() }
            context.addPath(tiles.region)
            context.clip()
            tiles.draw(in: context, limit: budget) { rect, canvas, decodeSize in
                switch source {
                case .image(let reference): drawImage(reference, rect, canvas, decodeSize)
                case .gradient(let gradient):
                    gradient.draw(in: canvas, rect: rect, em: em, currentColor: currentColor, pixelLimit: budget)
                }
            }
        }
    }

    /// @brief 解析后的有效背景图层列表（按 CSS 声明顺序，最多 32 层）。
    let layers: [Layer]
    /// @brief `background-color` 使用的裁切盒（由最底层背景对应的 `background-clip` 决定）。
    let colorClip: EBookMaskImage.Box

    /// @brief 各背景长写属性的 CSS 初始默认值映射表。
    private static let initial: [String: String] = [
        "background-image": "none", "background-position": "0% 0%", "background-size": "auto",
        "background-repeat": "repeat", "background-origin": "padding-box", "background-clip": "border-box", "background-attachment": "scroll",
        "background-color": "transparent", "background-blend-mode": "normal"
    ]
    /// @brief CSS 全局关键字列表。
    private static let global = ["initial", "inherit", "unset", "revert", "revert-layer"]

    /**
     * @brief 解析合法的背景参考盒关键字（仅允许 `border-box`、`padding-box`、`content-box`）。
     *
     * @param value 属性值字符串。
     * @return 对应的盒模型枚举；不合法时返回 `nil`。
     */
    private static func box(_ value: String) -> Box? {
        guard let box = Box(rawValue: value.lowercased()), [.border, .padding, .content].contains(box) else { return nil }
        return box
    }

    /**
     * @brief 将逗号分隔的 CSS 背景属性列表拆分为修剪空白后的子串数组。
     *
     * @param source 原始属性字符串。
     * @return 各图层对应的属性值子串数组。
     */
    private static func components(_ source: String) -> [Substring] {
        EBookCSS.components(source[...], separatedBy: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        }
    }

    /**
     * @brief 根据元素最终样式字典与资源解析器构造背景图层集合。
     *
     * 当各子属性列表长度与 `background-image` 不一致时，按 CSS 规范循环取模对齐。
     *
     * @param style 元素的 CSS 属性字典。
     * @param resolve 将 `url(...)` 地址解析为 `EBookReference` 的闭包。
     */
    init(style: [String: String], resolve: (String) -> EBookReference?) {
        func list(_ property: String) -> [Substring] { Self.components(style[property] ?? Self.initial[property]!) }
        let images = list("background-image")
        let origins = list("background-origin")
        let clips = list("background-clip")
        let positions = list("background-position")
        let sizes = list("background-size")
        let repeats = list("background-repeat")
        let attachments = list("background-attachment")
        let blendModes = list("background-blend-mode")
        func clip(at index: Int) -> Box { Self.box(String(clips[index % clips.count])) ?? .border }
        colorClip = clip(at: max(0, images.count - 1))
        layers = images.prefix(32).enumerated().compactMap { index, value in
            let source: Source
            switch Image(value) {
            case .url(let address):
                guard let reference = resolve(address) else { return nil }
                source = .image(reference)
            case .gradient(let gradient): source = .gradient(gradient)
            case nil, .some(.none): return nil
            }
            let (horizontal, vertical) = Placement.Repeat.pair(String(repeats[index % repeats.count]).lowercased())
                ?? (.repeatImage, .repeatImage)
            let placement = Placement(origin: Self.box(String(origins[index % origins.count])) ?? .padding,
                clip: clip(at: index),
                position: Placement.Position.parse(String(positions[index % positions.count]), forBasicShape: true)
                    ?? .init(x: .init(edge: 0), y: .init(edge: 0)),
                size: Placement.Size.parse(String(sizes[index % sizes.count]).lowercased(), allowsViewportUnits: true)
                    ?? .dimensions(nil, nil),
                horizontal: horizontal, vertical: vertical)
            return Layer(source: source, placement: placement,
                         fixedToPage: attachments[index % attachments.count].lowercased() == "fixed",
                         blendMode: EBookCSS.blendMode(String(blendModes[index % blendModes.count])) ?? .normal)
        }
    }

    /**
     * @brief 校验单个背景长写属性及其值是否符合支持的 CSS 语法。
     *
     * @param property 背景相关属性名（如 `background-image`、`background-size`）。
     * @param value 待校验的声明值字符串。
     * @return 属性值受支持时返回 `true`。
     */
    static func supports(_ property: String, _ value: String) -> Bool {
        if global.contains(value.lowercased()) { return true }
        guard value.utf8.count <= 16_384 else { return false }
        let values = components(value)
        guard (1...32).contains(values.count) else { return false }
        return values.allSatisfy { part in
            let normalized = part.lowercased()
            switch property {
            case "background-image": return Image(part) != nil
            case "background-position": return Placement.Position.parse(normalized, forBasicShape: true) != nil
            case "background-size": return Placement.Size.parse(normalized, allowsViewportUnits: true) != nil
            case "background-repeat": return Placement.Repeat.pair(normalized) != nil
            case "background-attachment": return ["scroll", "local", "fixed"].contains(normalized)
            case "background-blend-mode": return EBookCSS.blendMode(normalized) != nil
            case "background-origin", "background-clip": return box(normalized) != nil
            case "background-color":
                return values.count == 1 && (normalized == "currentcolor" || EBookCSSColor.resolve(normalized) != nil)
            default: return true
            }
        }
    }

    /**
     * @brief 将 `background` 简写声明展开为所有背景长写属性字典。
     *
     * 按 CSS 规范仅允许最末一层声明 `background-color`，并重置 `background-blend-mode` 为 `normal`。
     *
     * @param value `background` 简写属性值。
     * @return 展开后的长写属性字典；声明非法或超限时返回空字典。
     */
    static func declarations(_ value: String) -> [String: String] {
        let normalized = value.lowercased()
        if global.contains(normalized) || normalized.contains("var(") { return initial.mapValues { _ in value } }
        guard value.utf8.count <= 16_384 else { return [:] }
        let parts = components(value)
        guard (1...32).contains(parts.count) else { return [:] }
        var entries: [String: [String]] = [:]
        var color = initial["background-color"]!
        for (index, part) in parts.enumerated() {
            guard let layer = shorthandLayer(part) else { return [:] }
            if let declaredColor = layer["background-color"] {
                guard index == parts.count - 1 else { return [:] }
                color = declaredColor
            }
            for (key, fallback) in initial where key != "background-color" && key != "background-blend-mode" {
                entries[key, default: []].append(layer[key] ?? fallback)
            }
        }
        var result = entries.mapValues { $0.joined(separator: ", ") }
        result["background-color"] = color
        result["background-blend-mode"] = initial["background-blend-mode"]
        return result
    }

    /**
     * @brief 解析 `background` 简写中单个图层的分量声明。
     *
     * 支持可选的 `position / size` 斜杠语法、图像、重复、附着、参考盒与背景色。
     *
     * @param value 单层简写子串。
     * @return 解析出的该层长写键值映射；语法冲突或非法时返回 `nil`。
     */
    private static func shorthandLayer(_ value: Substring) -> [String: String]? {
        let sides = EBookCSS.components(value, separatedBy: "/")
        guard (1...2).contains(sides.count) else { return nil }
        let leading = EBookCSS.words(in: sides[0])
        guard !leading.isEmpty else { return nil }
        var trailing = sides.count == 2 ? EBookCSS.words(in: sides[1]) : []
        var result: [String: String] = [:]
        if sides.count == 2 {
            guard let first = trailing.first,
                  Placement.Size.parse(first.lowercased(), allowsViewportUnits: true) != nil else { return nil }
            var size = first.lowercased()
            trailing.removeFirst()
            if let second = trailing.first {
                let pair = size + " " + second.lowercased()
                if Placement.Size.parse(pair, allowsViewportUnits: true) != nil {
                    size = pair
                    trailing.removeFirst()
                }
            }
            result["background-size"] = size
        }

        var position: [String] = [], repeats: [String] = [], boxes: [String] = []
        for (index, token) in (leading + trailing).enumerated() {
            let lower = token.lowercased()
            if Image(token) != nil {
                guard result["background-image"] == nil else { return nil }
                result["background-image"] = String(token)
            } else if box(lower) != nil {
                boxes.append(lower)
            } else if Placement.Repeat.pair(lower) != nil {
                repeats.append(lower)
            } else if ["scroll", "fixed", "local"].contains(lower) {
                guard result["background-attachment"] == nil else { return nil }
                result["background-attachment"] = lower
            } else if lower == "currentcolor" || EBookCSSColor.resolve(lower) != nil {
                guard result["background-color"] == nil else { return nil }
                result["background-color"] = String(token)
            } else {
                guard index < leading.count else { return nil }
                position.append(lower)
            }
        }
        guard boxes.count <= 2 else { return nil }
        if let first = boxes.first {
            result["background-origin"] = first
            result["background-clip"] = boxes.last
        }
        if !repeats.isEmpty {
            let value = repeats.joined(separator: " ")
            guard Placement.Repeat.pair(value) != nil else { return nil }
            result["background-repeat"] = value
        }
        if !position.isEmpty {
            let value = position.joined(separator: " ")
            guard Placement.Position.parse(value, forBasicShape: true) != nil else { return nil }
            result["background-position"] = value
        } else if sides.count == 2 { return nil }
        return result
    }
}
