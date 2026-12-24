/**
 * @file Decorations.swift
 * @brief 生成 SVG 文本装饰线（下划线、上划线、删除线及实线/双线/虚线/点线/波浪线）渲染命令。
 */

import Foundation
import CSS
import GraphicsCore

extension SceneBuilder {
    /**
     * @brief 为已塑形的文本绘制对象绘制 CSS 文本装饰线，并将下划线/上划线写入背景命令流、返回前景删除线命令。
     *
     * @param layers 当前文本片段生效的 CSS 文本装饰层列表。
     * @param layout 已定位的文本绘制对象与行内基线。
     * @param style 当前文本片段的计算样式，用于求值 `fill-opacity` 与 `currentColor`。
     * @param user 当前视口的用户坐标尺寸。
     * @return 需叠加在字形之上的前景装饰线命令数组（`line-through`）。
     * @throws SVGError 当颜色/长度求值失败或波浪线、虚线与路径段数超出文档限制时抛出。
     * @note 定位后的字形串可能细至单个字素簇；该方法会先合并共线且首尾衔接的基线区间，避免虚线或波浪线在簇边界重置相位。
     */
    func drawDecorations(_ layers: [CSSTextDecoration], layout: SVGTextLayout,
                         style: CSSComputedStyle, user: Size2D, warp: TextWarp?,
                         bindings: [Int: (paint: PaintBinding, opacity: Double)], world: Affine2D) throws -> [SVGCommand] {
        var foreground: [SVGCommand] = []
        let alpha = try style.opacity("fill-opacity")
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
            let context = try CSSLengthContext(basis: em, em: em, rem: 16, ex: em / 2, ch: em / 2, viewport: user)
            let map = Affine2D(a: d.x / length, b: d.y / length, c: -d.y / length, d: d.x / length,
                               tx: span.start.x, ty: span.start.y)
            for (index, layer) in layers.enumerated() {
                try Task.checkCancellation()
                let binding = bindings[index]
                let brush: Brush
                switch binding?.paint {
                case .tile?: brush = try .color(white())
                case .brush(let resolved)?:
                    guard let resolved else { continue }
                    brush = resolved
                case nil:
                    let color: ColorValue
                    switch layer.color {
                    case .currentColor: color = try style.paintColor("currentColor")
                    case .value(let value): color = value
                    }
                    brush = try .color(color.scaledAlpha(alpha))
                }
                let width = try layer.thickness?.resolve(in: context) ?? em / 16
                guard width > 0 else { continue }
                let offset = try layer.offset?.resolve(in: context) ?? em / 8
                for line in [CSSDecorationLine.underline, .overline, .lineThrough] where layer.lines.contains(line) {
                    let y = line == .underline ? offset : line == .overline ? -0.8 * em : -0.3 * em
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
                    if let binding, case .tile(let tile) = binding.paint {
                        let measure = try PathMeasure(drawn, tolerance: 0.05)
                        commands = try patternCommands(tile, path: drawn, paint: paint, fixed: false, opacity: binding.opacity,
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
