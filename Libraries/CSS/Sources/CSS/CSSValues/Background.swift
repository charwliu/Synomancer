/**
 * @file Background.swift
 * @brief 定义背景尺寸、定位计算与背景图层解析及平铺布局逻辑。
 */

import Foundation
import GraphicsCore

/**
 * @brief 表示 `background-size` 解析后的背景图像缩放模式。
 */
enum BackgroundSize: Sendable {
    /// @brief 等比缩放图像以完全覆盖背景定位区域。
    case cover
    /// @brief 等比缩放图像以完整容纳于背景定位区域内。
    case contain
    /// @brief 按显式宽高长度（`nil` 表示 `auto`）缩放图像。
    case dimensions(CSSLength?, CSSLength?)

    /**
     * @brief 从 `background-size` 声明字符串解析背景尺寸。
     *
     * @param value 已规范化的背景尺寸声明文本（如 `cover`、`contain` 或 1~2 个长度/`auto` 分量）。
     */
    init?(_ value: String) {
        if value == "cover" { self = .cover; return }
        if value == "contain" { self = .contain; return }
        let words = CSSSyntax.words(in: value[...]).map(String.init)
        guard (1...2).contains(words.count), words.allSatisfy({
            $0 == "auto" || CSSNumeric($0, nonnegative: true, allowsViewportUnits: true) != nil
        }) else { return nil }
        self = .dimensions(CSSLength(words[0]), words.count == 2 ? CSSLength(words[1]) : nil)
    }
}

/**
 * @brief 表示 `background-position` 解析后的二维锚点与偏移定位。
 */
struct BackgroundPosition: Sendable {
    /**
     * @brief 表示单个坐标轴上的对齐锚点比例与可选长度偏移。
     */
    private struct Axis: Sendable {
        /// @brief 相对参考边长的归一化锚点（`0` 为起点，`0.5` 为居中，`1` 为终点）。
        var anchor = 0.5
        /// @brief 相对该锚点的可选偏移长度。
        var offset: CSSLength?

        /**
         * @brief 在给定剩余空间与长度上下文中计算该轴的最终坐标值。
         *
         * @param space 该轴可用的剩余定位空间（容器尺寸减去图像尺寸）。
         * @param context CSS 长度单位求值上下文。
         * @return 求值后的轴向坐标。
         * @throws CSSError 当长度偏移求值失败时抛出。
         */
        func resolve(_ space: Double, _ context: CSSLengthContext) throws -> Double {
            let delta = try offset?.resolve(in: context.relative(to: space)) ?? 0
            return anchor * space + (anchor == 1 ? -delta : delta)
        }
    }

    /// @brief 水平轴（`x`）与垂直轴（`y`）定位描述。
    private var x = Axis(), y = Axis()

    /**
     * @brief 从 1 至 4 词法的 `background-position` 字符串解析定位信息。
     *
     * @param source 背景定位声明文本。
     */
    init?(_ source: String) {
        let words = CSSSyntax.words(in: source[...]).map { $0.lowercased() }
        guard (1...4).contains(words.count) else { return nil }
        var axes: [Int: Axis] = [:], i = 0, centers = 0
        while i < words.count {
            let token = words[i]
            i += 1
            if token == "center" { centers += 1; continue }
            let index: Int
            var axis = Axis()
            if ["left", "right", "top", "bottom"].contains(token) {
                index = token == "top" || token == "bottom" ? 1 : 0
                axis.anchor = token == "right" || token == "bottom" ? 1 : 0
                if words.count > 2, i < words.count, let length = CSSLength(words[i]) {
                    axis.offset = length
                    i += 1
                }
            } else if words.count <= 2, let length = CSSLength(token) {
                index = i - 1
                axis = Axis(anchor: 0, offset: length)
            } else { return nil }
            guard axes[index] == nil else { return nil }
            axes[index] = axis
        }
        guard axes.count + centers == min(words.count, 2) else { return nil }
        x = axes[0] ?? x
        y = axes[1] ?? y
    }

    /**
     * @brief 计算背景图像在指定可用宽高空间内的二维偏移点。
     *
     * @param w 水平可用剩余宽度。
     * @param h 垂直可用剩余高度。
     * @param context CSS 长度单位求值上下文。
     * @return 解析得到的二维偏移坐标。
     * @throws CSSError 当任意轴偏移求值失败时抛出。
     */
    func point(_ w: Double, _ h: Double, _ context: CSSLengthContext) throws -> Point2D {
        try Point2D(x: x.resolve(w, context), y: y.resolve(h, context))
    }
}

extension CSSSyntax {
    /// @brief 背景参考盒关键字（`border-box`/`padding-box`/`content-box`）到 `CSSBox` 的映射表。
    static let boxesByName: [String: CSSBox] = ["border-box": .border, "padding-box": .padding, "content-box": .content]

    /**
     * @brief 将 `background-repeat` 声明解析为水平与垂直重复模式二元组。
     *
     * @param token 背景重复声明文本（支持 `repeat-x`、`repeat-y` 及 1~2 个轴关键字）。
     * @return 水平与垂直 `CSSRepeat` 二元组；语法非法时返回 `nil`。
     */
    static func repeatPair(_ token: String) -> (CSSRepeat, CSSRepeat)? {
        if token == "repeat-x" { return (.tile, .none) }
        if token == "repeat-y" { return (.none, .tile) }
        let modes: [String: CSSRepeat] = ["no-repeat": .none, "repeat": .tile, "round": .round, "space": .space]
        let words = words(in: token[...])
        guard (1...2).contains(words.count), let x = modes[String(words[0])],
              let y = modes[String(words[words.count - 1])] else { return nil }
        return (x, y)
    }

    /**
     * @brief 判断单个词法标记是否属于 CSS 图像值（如 `none`、`url(...)` 或各类渐变函数）。
     *
     * @param token 待检测的词法子串。
     * @return 若为合法的图像值前缀则返回 `true`，否则返回 `false`。
     */
    static func isImage(_ token: Substring) -> Bool {
        let name = token.prefix(while: { $0 != "(" }).lowercased()
        return ["none", "url", "image-set", "image", "cross-fade", "element", "paint"].contains(name)
            || name.hasSuffix("-gradient")
    }
}

extension CSSComputedStyle {
    /**
     * @brief 从当前计算样式提取背景色及所有有效背景图层。
     *
     * 按 CSS Backgrounds 规范循环对齐各列表属性长度，并将每个非 `none` 图像层解析为 `CSSBackgroundLayer`。
     *
     * @return 解析后的 `CSSBackground` 描述。
     * @throws CSSError 当图层数量超限、出现不支持的图像/附着模式或颜色无效时抛出；任务取消时抛出 `CancellationError`。
     */
    public func background() throws -> CSSBackground {
        var fields: [String: [String]] = [:]
        for key in CSSSyntax.backgroundInitial.keys where key != "background-color" {
            let list = CSSSyntax.components(token(key)[...], separatedBy: ",")
            guard list.count <= 32 else { throw CSSError.limitExceeded }
            fields[key] = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        var layers: [CSSBackgroundLayer] = []
        for (i, value) in (fields["background-image"] ?? []).enumerated() {
            try Task.checkCancellation()
            func field(_ key: String) -> String {
                guard let list = fields["background-" + key], !list.isEmpty else { return "" }
                return list[i % list.count].lowercased()
            }
            if value.lowercased() == "none" { continue }
            let image: CSSImage
            if let url = CSSSyntax.address(value[...], quoted: false), url.rest.isEmpty {
                image = .url(reference: url.url, base: self["background-image"]?.source ?? "")
            } else if let start = value.firstIndex(of: "("), value.last == ")" {
                let name = value[..<start].lowercased()
                let repeating = name.hasPrefix("repeating-")
                let function = String(name.dropFirst(repeating ? 10 : 0))
                guard ["linear-gradient", "radial-gradient", "conic-gradient"].contains(function)
                else { throw CSSError.unsupported(value) }
                image = .gradient(CSSGradient(repeating: repeating, function: function,
                    body: String(value[start...].dropFirst().dropLast())))
            } else { throw CSSError.unsupported(value) }
            guard let origin = CSSSyntax.boxesByName[field("origin")], let clip = CSSSyntax.boxesByName[field("clip")],
                  let pair = CSSSyntax.repeatPair(field("repeat")), let position = BackgroundPosition(field("position")),
                  let size = BackgroundSize(field("size")), field("attachment") == "scroll"
            else { throw CSSError.unsupported("background") }
            layers.append(CSSBackgroundLayer(image: image, origin: origin, clip: clip,
                horizontal: pair.0, vertical: pair.1, position: position, size: size))
        }
        return try CSSBackground(color: requiredColor("background-color", fallback: "transparent"), layers: layers)
    }
}

extension CSSBackgroundLayer {
    /**
     * @brief 计算该背景图层在指定定位盒内的首块平铺矩形（含缩放、取整与定位）。
     *
     * @param box 背景定位区域（`background-origin` 对应的盒矩形）。
     * @param intrinsic 图像的固有尺寸；无固有尺寸（如渐变）时传 `nil`，将回退使用 `box.size`。
     * @param context CSS 长度单位求值上下文。
     * @return 首块背景瓦片在相同坐标系下的矩形区域。
     * @throws CSSError 当输入几何尺寸非正/非有限或长度求值失败时抛出。
     */
    public func tile(in box: Rect2D, intrinsic: Size2D?, context: CSSLengthContext) throws -> Rect2D {
        let w = box.size.width, h = box.size.height
        let natural = intrinsic ?? box.size
        guard [w, h, natural.width, natural.height].allSatisfy({ $0.isFinite && $0 > 0 })
        else { throw CSSError.invalidEnvironment }
        var width: Double, height: Double
        var autoX = false, autoY = false
        switch size {
        case .cover, .contain:
            let sx = w / natural.width, sy = h / natural.height
            let factor: Double
            if case .cover = size { factor = max(sx, sy) } else { factor = min(sx, sy) }
            width = natural.width * factor
            height = natural.height * factor
        case let .dimensions(x, y):
            autoX = x == nil
            autoY = y == nil
            width = try x?.resolve(in: context.relative(to: w)) ?? natural.width
            height = try y?.resolve(in: context.relative(to: h)) ?? natural.height
            if intrinsic != nil {
                if autoX { width = height * natural.width / natural.height }
                if autoY { height = width * natural.height / natural.width }
            }
        }
        if horizontal == .round, width > 0 {
            width = w / max(1, (w / width).rounded())
            if vertical != .round, autoY, intrinsic != nil { height = width * natural.height / natural.width }
        }
        if vertical == .round, height > 0 {
            height = h / max(1, (h / height).rounded())
            if horizontal != .round, autoX, intrinsic != nil { width = height * natural.width / natural.height }
        }
        let offset = try position.point(w - width, h - height, context)
        let x = box.origin.x + (horizontal == .space && width * 2 <= w ? 0 : offset.x)
        let y = box.origin.y + (vertical == .space && height * 2 <= h ? 0 : offset.y)
        guard [x, y, width, height].allSatisfy(\.isFinite), width >= 0, height >= 0 else { throw CSSError.invalidEnvironment }
        return Rect2D(origin: Point2D(x: x, y: y), size: Size2D(width: width, height: height))
    }
}
