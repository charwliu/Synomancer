/**
 * @file EBookMath.swift
 * @brief 使用 HarfBuzz 与 GraphicsCore 实现数学表达式（MathML）的二维排版和矢量指令生成。
 */

import EBookStyles
import SwiftMathCore
import Foundation
@_spi(Rendering) import GraphicsCore
import GraphicsCoreHB

/**
 * @brief 已排版的数学公式布局结果，保存基线度量与矢量绘制指令树。
 */
public struct EBookMathLayout {
    /**
     * @brief 数学公式内部绘制图元枚举。
     */
    indirect enum Drawing {
        case shaped(HBLine, Point2D)
        /// @brief 实心填充矩形（用于分数线、上划线等）。
        case rule(Rect2D)
        /// @brief 按给定线宽描边的折线路径（用于根号勾线）。
        case stroke([Point2D], Double)
        /// @brief 按偏移量平移的子绘制指令分组。
        case group([Drawing], Point2D)
        /// @brief 施加仿射变换的子绘制指令分组（用于纵向拉伸括号定界符）。
        case transform([Drawing], Affine2D)
    }

    /**
     * @brief 排版过程中单个数学子表达式的盒模型与基线度量。
     */
    private struct Box {
        /// @brief 盒子总宽度。
        let width: Double
        /// @brief 基线以上的上升高度。
        let ascent: Double
        /// @brief 基线以下的下降深度。
        let descent: Double
        /// @brief 盒子包含的绘制指令列表。
        let drawing: [Drawing]

        /// @brief 盒子总高度（`ascent + descent`）。
        var height: Double { ascent + descent }

        /**
         * @brief 将当前盒子的绘制指令包装到指定偏移位置。
         *
         * @param x 相对父盒子的水平偏移。
         * @param baseline 相对父盒子基线的垂直偏移。
         * @return 平移后的分组绘制指令。
         */
        func placed(x: Double, baseline: Double) -> Drawing { .group(drawing, Point2D(x: x, y: baseline)) }
    }

    /// @brief 排版后公式的总宽度（至少为 `1`）。
    public let width: Double
    /// @brief 公式基线以上的上升高度（至少为 `1`）。
    public let ascent: Double
    /// @brief 公式基线以下的下降深度（非负）。
    public let descent: Double
    /// @brief 顶层绘制指令列表。
    let drawing: [Drawing]
    /// @brief 公式前景填充与描边颜色。
    let color: SRGBA

    private static let bundledMathFonts: [HBFonts] = {
        guard let bundle = Bundle.main.url(forResource: "ReaderMathFonts", withExtension: "bundle") else { return [] }
        return ["cmunrm", "cmunti", "cmunbx", "cmunbi", "latinmodern-math"].compactMap { name in
            let url = bundle.appendingPathComponent(name + ".otf")
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return try? HBSystemFonts.shared.embedded(data)
        }
    }()

    /// @brief 为数学记号自定义解析字体的回调类型（参数依次为文本、记号样式与字号）。
    public typealias TokenFont = (String, EBookMathExpression.TokenStyle, Double) -> String?

    /// Shape standalone formulas with optional document-local typefaces.
    public init(_ expression: EBookMathExpression, family: String, size: Double, ink color: SRGBA, display: Bool,
                bold: Bool = false, italic: Bool = false, fontFiles: [URL] = [], tokenFont: TokenFont? = nil) {
        let base = EBookHBFont(families: [family], size: size, bold: bold, italic: italic)
        let faces = fontFiles.compactMap { url -> HBFonts? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return try? HBSystemFonts.shared.embedded(data)
        }
        self.init(expression, resolvedFont: .hb(base), ink: color, display: display,
                  tokenFont: tokenFont, embedded: faces)
    }

    /**
     * @brief 将数学表达式树排版为可直接绘制的布局结果。
     *
     * @param expression 待排版的数学表达式抽象语法树。
     * @param font 基础排版字体。
     * @param ink 公式绘制前景色。
     * @param display 是否按独立展示公式（display mode）样式排版。
     * @param tokenFont 可选的自定义记号字体提供闭包，默认为 `nil`。
     */

    init(_ expression: EBookMathExpression, resolvedFont: EBookFont, ink color: SRGBA, display: Bool,
         tokenFont: TokenFont? = nil, embedded: [HBFonts] = [], usesBundledMathFonts: Bool = false) {
        var baseFont = resolvedFont
        var mathFonts = embedded
        if usesBundledMathFonts, !Self.bundledMathFonts.isEmpty, case .hb(let source) = resolvedFont {
            let families = ["CMU Serif", "Latin Modern Math"] + source.families
            baseFont = .hb(EBookHBFont(families: families, size: source.size, italic: source.italic,
                                      features: source.features, weight: source.weight))
            mathFonts = Self.bundledMathFonts + embedded
        }
        let renderer = Composer(font: baseFont, color: color, tokenFont: tokenFont, embedded: mathFonts)
        let box = renderer.layout(expression, em: resolvedFont.size, display: display)
        width = max(1, box.width)
        ascent = max(1, box.ascent)
        descent = max(0, box.descent)
        drawing = box.drawing
        self.color = color
    }

    /// Replays the already laid out math as frozen glyphs and filled vector outlines.
    func appendArtwork(to builder: inout EBookPageArtwork.Builder, baseline: Point2D, scale: Double) throws {
        let ink = color
        func append(_ items: [Drawing]) throws {
            for item in items {
                try Task.checkCancellation()
                switch item {
                case let .shaped(line, origin):
                    try EBookHBText.paint(line, at: origin) { path, _ in
                        builder.commands.append(.fillPath(ink, path))
                    }
                case .rule(let rect):
                    if rect.size.width > 0 && rect.size.height > 0 { builder.commands.append(.fill(ink, rect)) }
                case let .stroke(points, thickness):
                    guard let first = points.first, points.count > 1 else { continue }
                    let path = [PathElement2D.move(first)] + points.dropFirst().map(PathElement2D.line)
                    let pen = try StrokeStyle(width: thickness, join: .round, miterLimit: 10)
                    builder.commands.append(.fillPath(ink, try pen.strokeOutline(path)))
                case let .group(children, offset):
                    try appendGroup(children, transform: .init(a: 1, b: 0, c: 0, d: 1, tx: offset.x, ty: offset.y))
                case let .transform(children, transform):
                    try appendGroup(children, transform: transform)
                }
            }
        }
        func appendGroup(_ items: [Drawing], transform: Affine2D) throws {
            builder.commands += [.save, .transform(transform)]
            try append(items)
            builder.commands.append(.restore)
        }
        try appendGroup(drawing, transform: Affine2D(a: scale, b: 0, c: 0, d: scale,
                                                              tx: baseline.x, ty: baseline.y))
    }

    /**
     * @brief 递归将数学表达式节点组合为带基线度量的排版盒子。
     */
    private struct Composer {
        /// @brief 基础数学字体。
        let font: EBookFont
        /// @brief 绘制前景色。
        let color: SRGBA
        /// @brief 可选的自定义记号字体解析闭包。
        let tokenFont: TokenFont?
        let embedded: [HBFonts]

        /**
         * @brief 递归排版单个数学表达式节点。
         *
         * @param expression 目标表达式节点。
         * @param em 当前层级的字号（单位：点）。
         * @param display 是否处于独立展示模式，默认为 `false`。
         * @return 排版生成的几何与绘制盒子。
         */
        func layout(_ expression: EBookMathExpression, em: Double, display: Bool = false) -> Box {
            let smaller = max(em * 0.72, min(em, 4))
            switch expression {
            case let .token(text, style): return token(text, style: style, em: em)
            case .group(let nodes): return group(nodes.map { layout($0, em: em, display: display) })
            case .space(let width): return Box(width: em * width, ascent: 0, descent: 0, drawing: [])
            case let .fraction(num, den, rule, style):
                let displaySize = em * 0.86
                let (size, compact): (Double, Bool) = switch style {
                case .automatic: (display ? em * 0.94 : smaller, false)
                case .compact: (max(em * 0.50, min(em, 4)), true)
                case .standard: display ? (displaySize, false) : (max(em * 0.55, min(em, 4)), true)
                case .display: (displaySize, false)
                }
                return fraction(layout(num, em: size), layout(den, em: size), em: em, rule: rule, compact: compact)
            case let .radical(content, degree):
                return radical(layout(content, em: em), degree: degree.map { layout($0, em: smaller * 0.82) }, em: em)
            case .overline(let content):
                let body = layout(content, em: em, display: display)
                let thickness = max(0.7, em * 0.055)
                let ascent = body.ascent + em * 0.12 + thickness
                let rule = Rect2D(origin: .init(x: 0, y: -ascent), size: .init(width: body.width, height: thickness))
                return Box(width: body.width, ascent: ascent, descent: body.descent, drawing: body.drawing + [.rule(rule)])
            case let .fenced(content, open, close):
                let body = layout(content, em: em, display: display)
                return group([fence(open, around: body, em: em), body, fence(close, around: body, em: em)])
            case let .script(content, sub, sup):
                return scripts(layout(content, em: em), lower: sub.map { layout($0, em: smaller) },
                               upper: sup.map { layout($0, em: smaller) }, em: em, centered: false)
            case let .limits(content, below, above):
                return scripts(layout(content, em: em), lower: below.map { layout($0, em: smaller) },
                               upper: above.map { layout($0, em: smaller) }, em: em, centered: true)
            case .matrix(let rows, let styles):
                return matrix(rows.map { $0.map { layout($0, em: em) } }, styles: styles, em: em)
            }
        }

        /**
         * @brief 将单个文本或运算符记号排版为 `HBLine` 盒子，并为非标点运算符添加左右间距。
         *
         * @param text 记号字符串。
         * @param style 记号样式类别。
         * @param em 当前字号。
         * @return 包含文本行绘制指令的盒子。
         */
        private func token(_ text: String, style: EBookMathExpression.TokenStyle, em: Double) -> Box {
            let pad = style == .operation && ![",", "."].contains(text) ? em * 0.11 : 0
            switch font {
            case .hb(let source):
                let families = tokenFont?(text, style, em).map { [$0] } ?? source.families
                let face = EBookHBFont(families: families, size: em, bold: style == .bold || source.bold,
                                       italic: style == .identifier || style == .italic || source.italic,
                                       features: source.features)
                let value = NSAttributedString(string: text, attributes: [.ebookHBFont: face, .ebookMathInk: color])
                guard let body = try? EBookHBText(value, embedded: embedded, mode: .horizontal),
                      let line = try? body.svgRow(0..<value.length) else {
                    return Box(width: 0, ascent: 0, descent: 0, drawing: [])
                }
                return Box(width: line.advance + 2 * pad, ascent: line.ascent, descent: line.descent,
                           drawing: [.shaped(line, Point2D(x: pad, y: 0))])
            }
        }

        /**
         * @brief 将一组盒子沿同一基线水平顺序拼接。
         *
         * @param boxes 待拼接的子盒子数组。
         * @return 合并后的水平分组盒子。
         */
        private func group(_ boxes: [Box]) -> Box {
            var x: Double = 0
            let drawing = boxes.map { box in
                let part = box.placed(x: x, baseline: 0)
                x += box.width
                return part
            }
            return Box(width: x, ascent: boxes.map(\.ascent).max() ?? 0, descent: boxes.map(\.descent).max() ?? 0, drawing: drawing)
        }

        /**
         * @brief 排版包裹主体的左右定界符（如括号），必要时纵向拉伸以覆盖主体高度。
         *
         * @param character 定界符字符。
         * @param body 被包裹的主体盒子。
         * @param em 当前字号。
         * @return 适配高度后的定界符盒子。
         */
        private func fence(_ character: String, around body: Box, em: Double) -> Box {
            let base = token(character, style: .text, em: em)
            guard !character.isEmpty, base.height > 0, body.height > base.height else { return base }
            let scale = (body.height + em * 0.1) / base.height
            let shift = (body.descent - body.ascent - (base.descent - base.ascent) * scale) / 2
            let transform = Affine2D(a: 1, b: 0, c: 0, d: scale, tx: 0, ty: shift)
            return Box(width: base.width, ascent: base.ascent * scale - shift, descent: base.descent * scale + shift,
                       drawing: [.transform(base.drawing, transform)])
        }

        /**
         * @brief 排版分数的分子、分母与分数线。
         *
         * @param num 分子盒子。
         * @param den 分母盒子。
         * @param em 基准字号。
         * @param rule 分数线相对粗细倍率（为 `0` 时不绘制分数线）。
         * @param compact 是否采用紧凑间距样式。
         * @return 组合后的分数盒子。
         */
        private func fraction(_ num: Box, _ den: Box, em: Double, rule: Double, compact: Bool) -> Box {
            let width = max(num.width, den.width) + em * (compact ? 0.18 : 0.25)
            let bar = -em * 0.25
            let gap = em * (compact ? 0.02 : 0.13)
            let thickness = rule * (compact ? max(0.55, em * 0.04) : max(0.7, em * 0.055))
            let up = bar - thickness / 2 - gap - num.descent
            let down = bar + thickness / 2 + gap + den.ascent
            var drawing = [num.placed(x: (width - num.width) / 2, baseline: up),
                           den.placed(x: (width - den.width) / 2, baseline: down)]
            if thickness > 0 { drawing.append(.rule(Rect2D(origin: .init(x: 0, y: bar - thickness / 2), size: .init(width: width, height: thickness)))) }
            return Box(width: width, ascent: num.ascent - up, descent: max(0, down + den.descent), drawing: drawing)
        }

        /**
         * @brief 排版平方根或带根次（degree）的根式。
         *
         * @param content 被开方数内容盒子。
         * @param degree 可选的根指数盒子。
         * @param em 当前字号。
         * @return 包含根号折线与被开方内容的盒子。
         */
        private func radical(_ content: Box, degree: Box?, em: Double) -> Box {
            let thickness = max(0.7, em * 0.065)
            let hook = max(em * 0.64, (degree?.width ?? 0) + em * 0.2)
            let cap = -content.ascent - em * 0.13 - thickness
            let width = hook + content.width + em * 0.13
            let baseline = cap + em * 0.34
            let stroke = [
                Point2D(x: em * 0.04, y: -em * 0.21), Point2D(x: hook * 0.30, y: -em * 0.29),
                Point2D(x: hook * 0.55, y: content.descent), Point2D(x: hook, y: cap),
                Point2D(x: width, y: cap)
            ]
            var drawing: [Drawing] = [.stroke(stroke, thickness), content.placed(x: hook + em * 0.06, baseline: 0)]
            if let degree { drawing.append(degree.placed(x: 0, baseline: baseline)) }
            let ascent = max(-cap + thickness / 2, (degree?.ascent ?? 0) - baseline)
            return Box(width: width + thickness / 2, ascent: ascent, descent: content.descent + thickness / 2, drawing: drawing)
        }

        /**
         * @brief 排版上下标（右侧偏移）或上下限（居中堆叠）。
         *
         * @param base 主体盒子。
         * @param lower 可选的下标或下限盒子。
         * @param upper 可选的上标或上限盒子。
         * @param em 当前字号。
         * @param centered 为 `true` 时按上下限居中排布，为 `false` 时按角标右置排布。
         * @return 组合后的角标/限域盒子。
         */
        private func scripts(_ base: Box, lower: Box?, upper: Box?, em: Double, centered: Bool) -> Box {
            let scriptWidth = max(lower?.width ?? 0, upper?.width ?? 0)
            let gap = em * (centered ? 0.10 : 0.035)
            let width = centered ? max(base.width, scriptWidth) : base.width + gap + scriptWidth
            func start(_ child: Box) -> Double { centered ? (width - child.width) / 2 : base.width + gap }
            var rise: Double
            var drop: Double
            if centered {
                rise = base.ascent + gap + (upper?.descent ?? 0)
                drop = base.descent + gap + (lower?.ascent ?? 0)
            } else {
                let reference = font.resized(em)
                // Start near the x-height of ordinary letters. Tall compound bases
                // still move their scripts out with the excess height or depth.
                let extraAscent = max(0, base.ascent - max(reference.ascent, em * 0.91))
                let extraDescent = max(0, base.descent - max(reference.descent, em * 0.24))
                rise = max(em * 0.33, reference.xHeight * 0.76) + extraAscent
                drop = max(em * 0.15, reference.xHeight * 0.36) + extraDescent
                if let upper, let lower {
                    let extra = max(0, upper.descent + lower.ascent + em * 0.06 - rise - drop)
                    rise += extra / 2
                    drop += extra / 2
                }
            }
            var ascent = base.ascent
            var descent = base.descent
            var drawing = [base.placed(x: centered ? (width - base.width) / 2 : 0, baseline: 0)]
            if let upper {
                drawing.append(upper.placed(x: start(upper), baseline: -rise))
                ascent = max(ascent, rise + upper.ascent)
            }
            if let lower {
                drawing.append(lower.placed(x: start(lower), baseline: drop))
                descent = max(descent, drop + lower.descent)
            }
            return Box(width: width, ascent: ascent, descent: descent, drawing: drawing)
        }

        /**
         * @brief 将二维矩阵单元盒子按列宽居中、按行基线对齐并整体相对数学轴居中。
         *
         * @param rows 二维行优先的单元盒子数组。
         * @param em 当前字号。
         * @return 排版完成的矩阵盒子。
         */
        private func matrix(_ rows: [[Box]], styles: [[EBookMathExpression.CellStyle]], em: Double) -> Box {
            let cells = rows.enumerated().map { row, boxes in
                var column = 0
                return boxes.enumerated().map { index, box in
                    let style = styles.indices.contains(row) && styles[row].indices.contains(index)
                        ? styles[row][index] : EBookMathExpression.CellStyle()
                    let columns = column..<(column + style.columnSpan)
                    column = columns.upperBound
                    return (box: box, columns: columns, alignment: style.alignment)
                }
            }
            let count = cells.compactMap { $0.last?.columns.upperBound }.max() ?? 0
            let columnGap = em * 0.6
            var widths = [Double](repeating: 0, count: count)
            for cell in cells.joined() where cell.columns.count == 1 {
                let column = cell.columns.lowerBound
                widths[column] = max(widths[column], cell.box.width)
            }
            // Grow the trailing track for spanning text so it cannot displace earlier alignment points.
            for cell in cells.joined() where cell.columns.count > 1 {
                let space = widths[cell.columns].reduce(0, +) + columnGap * Double(cell.columns.count - 1)
                widths[cell.columns.upperBound - 1] += max(0, cell.box.width - space)
            }
            let starts = widths.reduce(into: [0.0]) { $0.append($0.last! + $1 + columnGap) }
            let rowGap = em * 0.31
            let rowMetrics = rows.map { ($0.map(\.ascent).max() ?? 0, $0.map(\.descent).max() ?? 0) }
            let height = rowMetrics.reduce(0) { $0 + $1.0 + $1.1 } + rowGap * Double(max(0, rows.count - 1))
            let width = widths.reduce(0, +) + columnGap * Double(max(0, count - 1))
            let ascent = height / 2 + em * 0.23
            var top = -ascent
            var drawing: [Drawing] = []
            for (row, metrics) in zip(cells, rowMetrics) {
                for cell in row {
                    let start = starts[cell.columns.lowerBound]
                    let slack = starts[cell.columns.upperBound] - start - columnGap - cell.box.width
                    let offset: Double = switch cell.alignment {
                    case .left: 0
                    case .center: slack / 2
                    case .right: slack
                    }
                    drawing.append(cell.box.placed(x: start + offset, baseline: top + metrics.0))
                }
                top += metrics.0 + metrics.1 + rowGap
            }
            return Box(width: width, ascent: ascent, descent: max(0, height - ascent), drawing: drawing)
        }
    }
}
