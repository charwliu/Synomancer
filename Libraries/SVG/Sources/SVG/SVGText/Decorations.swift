/**
 * @file Decorations.swift
 * @brief 生成 SVG 文本装饰线（下划线、上划线、删除线及实线/双线/虚线/点线/波浪线）渲染命令。
 */

import Foundation
@_spi(Values) @_spi(Parsing) import CSS
import GraphicsCore

enum DecorationInk {
    case brush(Brush?, fromFont: Bool)
    case band(Paint, source: Int)
    case tile(PatternTile, Double)
}

struct DecorationBand {
    static func supportsFill(_ fill: Brush?) -> Bool {
        switch fill {
        case nil, .color?, .solid?: return true
        default: return false
        }
    }

    let source: Int
    var command: Int
    let passes: Int
    let left, right, top, bottom: Double
}

extension SceneBuilder {
    /**
     * @brief 为已塑形的文本绘制对象绘制 CSS 文本装饰线，并将下划线/上划线写入背景命令流、返回前景删除线命令。
     *
     * @param layers 当前文本片段生效的 CSS 文本装饰层列表。
     * @param layout 已定位的文本绘制对象与行内基线。
     * @param content 提供装饰声明处字号和根字号。
     * @param part 当前片段及其计算样式。
     * @param user 当前视口的用户坐标尺寸。
     * @return 需叠加在字形之上的前景装饰线命令数组（`line-through`）。
     * @throws SVGError 当颜色/长度求值失败或波浪线、虚线与路径段数超出文档限制时抛出。
     * @note 定位后的字形串可能细至单个字素簇；该方法会先合并共线且首尾衔接的基线区间，避免虚线或波浪线在簇边界重置相位。
     */
    func drawDecorations(_ layers: ArraySlice<CSSTextDecoration>, layout: SVGTextLayout,
                         content: TextContent, part: TextPart, user: Size2D, warp: TextWarp?,
                         bindings: [Int: DecorationInk], world: Affine2D,
                         previous: [CSSDecorationLine: DecorationBand],
                         bands: inout [CSSDecorationLine: DecorationBand]) throws -> [SVGCommand] {
        var foreground: [SVGCommand] = []
        let outlineFont = layout.text.fonts as? SVGOutlineFont
        var spans: [(start: Point2D, end: Point2D, size: Double)] = []
        var baselines = layout.uprightBaselines.makeIterator()
        for (index, run) in layout.text.runs.enumerated() {
            guard let first = run.glyphs.first else { continue }
            let width = run.glyphs.reduce(0.0) { $0 + run.inlineAdvance(of: $1) }
            let frame = run.orientation == .horizontal ? nil : baselines.next()
            let start = frame == nil ? first.position : Point2D(0, run.fontSize / 2)
            let a = (frame ?? run.runToUser).map(start)
            let naturalEnd = (frame ?? run.runToUser).map(start + Point2D(width, 0))
            let direction = naturalEnd - a
            let length = hypot(direction.x, direction.y)
            guard length > 0 else { continue }
            let spacing = layout.decorationSpacing.isEmpty ? 0 : layout.decorationSpacing[index]
            let adjusted = length + spacing
            guard adjusted > 0 else { continue }
            let b = spacing == 0 ? naturalEnd : a + Point2D(direction.x * adjusted / length,
                                                           direction.y * adjusted / length)
            if let last = spans.last, last.size == run.fontSize,
               abs(last.end.x - a.x) < 1e-6, abs(last.end.y - a.y) < 1e-6 {
                let previous = last.end - last.start
                let dot = previous.x * direction.x + previous.y * direction.y
                let cross = previous.x * direction.y - previous.y * direction.x
                if dot > 0 && abs(cross) <= 1e-8 * hypot(previous.x, previous.y) * length {
                    spans[spans.count - 1].end = b
                    continue
                }
            }
            spans.append((a, b, run.fontSize))
        }
        for span in spans {
            let d = span.end - span.start
            let length = hypot(d.x, d.y)
            guard length > 0 else { continue }
            let em = span.size
            let map = Affine2D(a: d.x / length, b: d.y / length, c: -d.y / length, d: d.x / length,
                               tx: span.start.x, ty: span.start.y)
            for index in layers.indices {
                let layer = layers[index]
                let declaration = content.decorationDeclaration(at: part.node, layer: index)
                let size = declaration?.em ?? em
                let context = try CSSLengthContext(basis: em, em: size, rem: content.rootFontSize,
                                                   ex: size / 2, ch: size / 2, viewport: user)
                let binding = bindings[index]
                try Task.checkCancellation()
                // Closed bands need font-space bounds. Plain CSS lines keep
                // the automatic pen metrics unless the owner requests from-font.
                let face: SVGOutlineFont?
                let brush: Brush?
                switch binding {
                case .band?:
                    face = outlineFont
                    brush = nil
                case .tile?:
                    face = nil
                    brush = try .color(white())
                case .brush(let resolved, let fromFont)?:
                    guard let resolved else { continue }
                    face = fromFont ? outlineFont : nil
                    brush = resolved
                case nil:
                    let style = declaration?.style ?? part.style
                    let alpha = try style.opacity("fill-opacity")
                    let fromFont = declaration?.style["text-decoration-thickness"]?.tokens.lowercased() == "from-font"
                    face = fromFont ? outlineFont : nil
                    let color: ColorValue
                    switch layer.color {
                    case .currentColor: color = try style.paintColor("currentColor")
                    case .value(let value): color = value
                    }
                    brush = try .color(color.scaledAlpha(alpha))
                }
                for line in [CSSDecorationLine.underline, .overline, .lineThrough] where layer.lines.contains(line) {
                    let thickness = line == .underline ? face?.underlineThickness :
                        (line == .lineThrough ? face?.strikeThickness : face?.overlineThickness)
                    let width = try layer.thickness?.resolve(in: context) ?? em * (thickness ?? 1.0 / 16)
                    guard width > 0 else { continue }
                    let y: Double
                    switch line {
                    case .underline:
                        let fallback = face?.underlineOffset.map { $0 * em } ?? (face == nil ? em / 8 : width / 2)
                        y = try layer.offset?.resolve(in: context) ?? fallback
                    case .overline: y = (face?.overlineOffset ?? -0.8) * em
                    case .lineThrough: y = (face?.strikeOffset ?? -0.3) * em
                    }
                    if case .band(let paint, let source)? = binding {
                        // A stroked decoration has an interior and an outline.
                        // Stroke the closed perimeter, not the baseline itself.
                        guard segments >= 5 else { throw SVGError.limitExceeded }
                        segments -= 5
                        let top = y - width / 2, bottom = y + width / 2
                        // Use the decoration owner's order, including inherited
                        // paint-order on a use instance. Extend both passes together.
                        let order = content.styles[source]?["paint-order"].flatMap { CSSSyntax.svgPaintOrder($0.tokens) }
                        let paints: [Paint]
                        if let fill = paint.fill, order?.first(where: { $0 != "markers" }) == "stroke" {
                            paints = try [Paint(fill: nil, stroke: paint.stroke, style: paint.style),
                                          Paint(fill: fill, rule: paint.rule)]
                        } else {
                            paints = [paint]
                        }
                        func commands(_ path: [PathElement2D]) -> [SVGCommand] {
                            paints.map { .path(path, paint: $0, nonScalingStroke: false) }
                        }
                        // A glyph paint change must not close the inherited outline
                        // twice at a shared edge. Backgrounds extend in place, while a
                        // strike must follow the last glyph of the continued span.
                        if layers.count == 1, spans.count == 1,
                           part.pathID == nil, warp == nil, d.y == 0, d.x > 0,
                           case .color? = paint.stroke, DecorationBand.supportsFill(paint.fill) {
                            let a = span.start.y + top, b = span.start.y + bottom
                            let position = content.positions[part.range.lowerBound]
                            var left = span.start.x, slot = output.commands.count
                            if let previous = previous[line], previous.source == source,
                               previous.passes == paints.count,
                               line != .lineThrough || previous.command == output.commands.count - previous.passes,
                               position.x == nil, position.y == nil,
                               abs(previous.right - left) < 1e-6, previous.top == a, previous.bottom == b {
                                left = previous.left
                                slot = previous.command
                            }
                            let right = span.end.x
                            let band = commands([.move(.init(left, a)), .line(.init(right, a)),
                                                 .line(.init(right, b)), .line(.init(left, b)), .close])
                            if line == .lineThrough {
                                // Only remove our own trailing strike, never an intervening
                                // glyph, group boundary or unrelated drawing command.
                                if slot < output.commands.count { output.commands.removeLast(band.count) }
                                foreground += band
                            } else if slot == output.commands.count {
                                output.commands += band
                            } else {
                                output.commands.replaceSubrange(slot..<(slot + band.count), with: band)
                            }
                            bands[line] = DecorationBand(source: source, command: slot, passes: band.count, left: left,
                                                         right: right, top: a, bottom: b)
                            continue
                        }
                        let band: [PathElement2D] = [.move(.init(0, top)), .line(.init(length, top)),
                            .line(.init(length, bottom)), .line(.init(0, bottom)), .close]
                        let projected = band.map { $0.mapped(map) }
                        let drawn = try warp?.path(projected, remaining: &segments) ?? projected
                        if line == .lineThrough { foreground += commands(drawn) }
                        else { output.commands += commands(drawn) }
                        continue
                    }
                    guard let brush else { continue }
                    var path: [PathElement2D] = [.move(.init(0, y))]
                    var dash: [Double] = []
                    var cap = LineCap.butt
                    switch layer.style {
                    case .wavy:
                        let n = ceil(length / (3 * width))
                        guard n > 0, n < Double(segments) else { throw SVGError.limitExceeded }
                        let step = length / n
                        for i in 0..<Int(n) {
                            if i.isMultiple(of: 1024) { try Task.checkCancellation() }
                            let peak = y + (i.isMultiple(of: 2) ? 2 : -2) * width
                            path.append(.quad(.init((Double(i) + 0.5) * step, peak), .init(Double(i + 1) * step, y)))
                        }
                    case .double:
                        path += [.line(.init(length, y)), .move(.init(0, y + 2 * width)), .line(.init(length, y + 2 * width))]
                    case .dashed: dash = [3 * width, 2 * width]
                    case .dotted: dash = [0, 2 * width]; cap = .round
                    case .solid: break
                    }
                    if path.count == 1 { path.append(.line(.init(length, y))) }
                    if !dash.isEmpty {
                        let cycles = ceil(length / dash.reduce(0, +))
                        guard cycles <= Double(segments / dash.count) else { throw SVGError.limitExceeded }
                        segments -= Int(cycles) * dash.count
                    }
                    guard path.count <= segments else { throw SVGError.limitExceeded }
                    segments -= path.count
                    let stroke = try StrokeStyle(width: width, startCap: cap, endCap: cap, dash: dash)
                    let paint = try Paint(fill: nil, stroke: brush, style: stroke)
                    let linePath = path.map { $0.mapped(map) }
                    let drawn = try warp?.path(linePath, remaining: &segments) ?? linePath
                    let commands: [SVGCommand]
                    if case .tile(let tile, let opacity)? = binding {
                        let measure = try PathMeasure(drawn, tolerance: 0.05)
                        commands = try patternCommands(tile, path: drawn, paint: paint, fixed: false, opacity: opacity,
                                                       space: EffectSpace(bounds: measure.bounds,
                                                                          viewport: .init(origin: .zero, size: user)),
                                                       world: world, paintArea: measure.strokeBounds(stroke))
                    } else {
                        commands = [.path(drawn, paint: paint, nonScalingStroke: false)]
                    }
                    if line == .lineThrough { foreground += commands }
                    else { output.commands += commands }
                }
            }
        }
        return foreground
    }
}
