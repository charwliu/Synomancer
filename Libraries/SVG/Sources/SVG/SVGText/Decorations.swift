import Foundation
import CSS
import GraphicsCore

extension SceneBuilder {
    // Positioned runs can be as small as one cluster. Join contiguous baselines
    // before dashing so a shaped cluster boundary never resets the wave.
    func drawDecorations(_ layers: [CSSTextDecoration], text: TextSnapshot,
                         style: CSSComputedStyle, user: Size2D) throws -> [SVGCommand] {
        var foreground: [SVGCommand] = []
        let alpha = try style.opacity("fill-opacity")
        var spans: [(start: Point2D, end: Point2D, size: Double)] = []
        for run in text.runs {
            guard let first = run.glyphs.first else { continue }
            let width = run.glyphs.reduce(0.0) { $0 + $1.advance.x }
            let a = run.runToUser.map(first.position)
            let b = run.runToUser.map(first.position + Point2D(width, 0))
            if let last = spans.last, last.size == run.fontSize, last.start.y == last.end.y,
               a.y == b.y, abs(last.end.y - a.y) < 1e-6, abs(last.end.x - a.x) < 1e-6 {
                spans[spans.count - 1].end = b
            } else { spans.append((a, b, run.fontSize)) }
        }
        for span in spans {
            let d = span.end - span.start
            let length = hypot(d.x, d.y)
            guard length > 0 else { continue }
            let em = span.size
            let context = try CSSLengthContext(basis: em, em: em, rem: 16, ex: em / 2, ch: em / 2, viewport: user)
            let map = Affine2D(a: d.x / length, b: d.y / length, c: -d.y / length, d: d.x / length,
                               tx: span.start.x, ty: span.start.y)
            for layer in layers {
                try Task.checkCancellation()
                let color: ColorValue
                switch layer.color {
                case .currentColor: color = try style.paintColor("currentColor")
                case .value(let value): color = value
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
                    let paint = try Paint(fill: nil, stroke: .color(color.scaledAlpha(alpha)), style: stroke)
                    let command = SVGCommand.path(path.map { $0.mapped(map) }, paint: paint, nonScalingStroke: false)
                    if line == .lineThrough { foreground.append(command) }
                    else { output.commands.append(command) }
                }
            }
        }
        return foreground
    }
}
