import CoreText
import Foundation

struct ReaderEPUBFormula: Sendable {
    let range: Range<Int>
    let display: Bool
    let expression: ReaderEPUBMathExpression?
    let fallbackImage: ReaderEPUBReference?
    let description: String
}

indirect enum ReaderEPUBMathExpression: Sendable {
    enum TokenStyle: Equatable, Sendable { case text, identifier, bold, italic, operation }
    enum FractionStyle: Sendable { case automatic, compact, standard, display }

    case token(String, TokenStyle)
    case group([Self])
    case fraction(Self, Self, rule: CGFloat, style: FractionStyle = .automatic)
    case radical(Self, index: Self?)
    case overline(Self)
    case fenced(Self, open: String, close: String)
    case script(Self, sub: Self?, sup: Self?)
    case limits(Self, below: Self?, above: Self?)
    case matrix([[Self]])
    case space(CGFloat)

    static func parse(_ root: ReaderEPUBMarkup.Node) throws -> Self? {
        var parser = Parser()
        return try parser.read(root, depth: 0)
    }

    var linearText: String {
        switch self {
        case .token(let text, _): return text
        case .group(let children): return children.map(\.linearText).joined()
        case let .fraction(numerator, denominator, _, _): return "(\(numerator.linearText))/(\(denominator.linearText))"
        case let .radical(content, index):
            return index.map { "root(\($0.linearText), \(content.linearText))" } ?? "sqrt(\(content.linearText))"
        case .overline(let content): return "overline(\(content.linearText))"
        case let .fenced(content, open, close): return open + content.linearText + close
        case let .script(base, sub, sup), let .limits(base, sub, sup):
            return base.linearText + (sub.map { "_(\($0.linearText))" } ?? "") + (sup.map { "^(\($0.linearText))" } ?? "")
        case .matrix(let rows):
            return "[" + rows.map { "[" + $0.map(\.linearText).joined(separator: ", ") + "]" }.joined(separator: "; ") + "]"
        case .space: return " "
        }
    }

    private struct Parser {
        var remainingNodes = 2048
        var remainingText = 8192

        mutating func read(_ node: ReaderEPUBMarkup.Node, depth: Int) throws -> ReaderEPUBMathExpression? {
            try Task.checkCancellation()
            remainingNodes -= 1
            guard remainingNodes >= 0, depth <= 48 else { return nil }
            let name = node.name.lowercased()
            let children = node.children
            switch name {
            case "mi", "mn", "mo", "mtext", "ms":
                guard children.isEmpty else { return nil }
                let text = node.rawText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                remainingText -= text.utf16.count
                guard remainingText >= 0 else { return nil }
                let font: TokenStyle
                switch node.attributes["mathvariant"] {
                case "bold", "bold-italic": font = .bold
                case "italic": font = .italic
                case "normal": font = name == "mo" ? .operation : .text
                default: font = name == "mi" && text.count == 1 ? .identifier : name == "mo" ? .operation : .text
                }
                let value = name == "ms"
                    ? (node.attributes["lquote"] ?? "“") + text + (node.attributes["rquote"] ?? "”") : text
                return .token(value, font)
            case "mspace":
                let width = node.attributes["width"] ?? "0"
                let value = width.hasSuffix("em") ? Double(width.dropLast(2)) : Double(width).map { $0 / 16 }
                let finite = value.flatMap { $0.isFinite ? $0 : nil } ?? 0
                return .space(CGFloat(min(8, max(0, finite))))
            case "semantics":
                guard let presentation = children.first, !["annotation", "annotation-xml"].contains(presentation.name.lowercased()) else { return nil }
                return try read(presentation, depth: depth + 1)
            case "mtable":
                var rows: [[ReaderEPUBMathExpression]] = []
                guard !children.isEmpty else { return nil }
                for child in children {
                    try Task.checkCancellation()
                    guard child.name.lowercased() == "mtr", !child.children.isEmpty,
                          child.children.allSatisfy({ $0.name.lowercased() == "mtd" }),
                          let row = try parseChildren(child.children, depth: depth + 1) else { return nil }
                    rows.append(row)
                }
                return .matrix(rows)
            default: break
            }
            guard let contents = try parseChildren(children, depth: depth) else { return nil }
            switch name {
            case "math", "mrow", "mstyle", "mtd": return .group(contents)
            case "mfrac" where contents.count == 2:
                let thickness = node.attributes["linethickness"] ?? "100%"
                let rule: CGFloat
                if thickness.hasSuffix("%"), let value = Double(thickness.dropLast()), value.isFinite {
                    rule = min(4, max(0, value / 100))
                } else { rule = thickness == "0" ? 0 : 1 }
                return .fraction(contents[0], contents[1], rule: rule)
            case "msqrt" where !contents.isEmpty: return .radical(.group(contents), index: nil)
            case "mroot" where contents.count == 2: return .radical(contents[0], index: contents[1])
            case "msub" where contents.count == 2: return .script(contents[0], sub: contents[1], sup: nil)
            case "msup" where contents.count == 2: return .script(contents[0], sub: nil, sup: contents[1])
            case "msubsup" where contents.count == 3: return .script(contents[0], sub: contents[1], sup: contents[2])
            case "munder" where contents.count == 2: return .limits(contents[0], below: contents[1], above: nil)
            case "mover" where contents.count == 2: return .limits(contents[0], below: nil, above: contents[1])
            case "munderover" where contents.count == 3: return .limits(contents[0], below: contents[1], above: contents[2])
            case "mfenced":
                let separators = Array((node.attributes["separators"] ?? ",").filter { !$0.isWhitespace })
                var group: [ReaderEPUBMathExpression] = [.token(node.attributes["open"] ?? "(", .text)]
                for (index, value) in contents.enumerated() {
                    if index > 0, !separators.isEmpty { group.append(.token(String(separators[min(index - 1, separators.count - 1)]), .operation)) }
                    group.append(value)
                }
                group.append(.token(node.attributes["close"] ?? ")", .text))
                return .group(group)
            default: return nil
            }
        }

        private mutating func parseChildren(_ children: [ReaderEPUBMarkup.Node], depth: Int) throws -> [ReaderEPUBMathExpression]? {
            var result: [ReaderEPUBMathExpression] = []
            for child in children {
                guard let expression = try read(child, depth: depth + 1) else { return nil }
                result.append(expression)
            }
            return result
        }
    }
}

/// Draws a formula in page coordinates. A box's origin is on its baseline.
struct ReaderEPUBMathLayout {
    private indirect enum Drawing {
        case text(CTLine, CGPoint)
        case rule(CGRect)
        case stroke([CGPoint], CGFloat)
        case group([Drawing], CGPoint)
        case transform([Drawing], CGAffineTransform)
    }

    private struct Box {
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        let drawing: [Drawing]

        var height: CGFloat { ascent + descent }

        func placed(x: CGFloat, baseline: CGFloat) -> Drawing { .group(drawing, CGPoint(x: x, y: baseline)) }
    }

    let width: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    private let drawing: [Drawing]
    private let color: CGColor

    typealias TokenFont = (String, ReaderEPUBMathExpression.TokenStyle, CGFloat) -> CTFont?

    init(_ expression: ReaderEPUBMathExpression, font: CTFont, color: CGColor, display: Bool, tokenFont: TokenFont? = nil) {
        let renderer = Composer(font: font, color: color, tokenFont: tokenFont)
        let box = renderer.layout(expression, em: CTFontGetSize(font), display: display)
        width = max(1, box.width)
        ascent = max(1, box.ascent)
        descent = max(0, box.descent)
        drawing = box.drawing
        self.color = color
    }

    func draw(in context: CGContext, baseline: CGPoint, scale: CGFloat = 1) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: baseline.x, y: baseline.y)
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(color)
        context.setStrokeColor(color)
        for item in drawing { draw(item, in: context) }
    }

    private func draw(_ item: Drawing, in context: CGContext) {
        switch item {
        case let .text(line, baseline):
            context.saveGState()
            context.translateBy(x: baseline.x, y: baseline.y)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            context.textPosition = .zero
            CTLineDraw(line, context)
            context.restoreGState()
        case .rule(let rect):
            context.fill(rect)
        case let .stroke(points, thickness):
            guard let first = points.first else { return }
            context.beginPath()
            context.move(to: first)
            for point in points.dropFirst() { context.addLine(to: point) }
            context.setLineWidth(thickness)
            context.setLineJoin(.round)
            context.strokePath()
        case let .group(items, offset):
            context.saveGState()
            context.translateBy(x: offset.x, y: offset.y)
            for child in items { draw(child, in: context) }
            context.restoreGState()
        case let .transform(items, transform):
            context.saveGState()
            context.concatenate(transform)
            for child in items { draw(child, in: context) }
            context.restoreGState()
        }
    }

    private struct Composer {
        let font: CTFont
        let color: CGColor
        let tokenFont: TokenFont?

        func layout(_ expression: ReaderEPUBMathExpression, em: CGFloat, display: Bool = false) -> Box {
            let smaller = max(em * 0.72, min(em, 4))
            switch expression {
            case let .token(text, style): return token(text, style: style, em: em)
            case .group(let nodes): return group(nodes.map { layout($0, em: em, display: display) })
            case .space(let width): return Box(width: em * width, ascent: 0, descent: 0, drawing: [])
            case let .fraction(num, den, rule, style):
                let displaySize = em * 0.86
                let (size, compact): (CGFloat, Bool) = switch style {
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
                let rule = CGRect(x: 0, y: -ascent, width: body.width, height: thickness)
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
            case .matrix(let rows):
                return matrix(rows.map { $0.map { layout($0, em: em) } }, em: em)
            }
        }

        private func token(_ text: String, style: ReaderEPUBMathExpression.TokenStyle, em: CGFloat) -> Box {
            let type = tokenFont?(text, style, em) ?? styledFont(style, em: em)
            let attributes: [NSAttributedString.Key: Any] = [
                .init(kCTFontAttributeName as String): type,
                .init(kCTForegroundColorAttributeName as String): color
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            let pad = style == .operation && ![",", "."].contains(text) ? em * 0.11 : 0
            return Box(width: width + 2 * pad, ascent: ascent, descent: descent, drawing: [.text(line, CGPoint(x: pad, y: 0))])
        }

        private func styledFont(_ style: ReaderEPUBMathExpression.TokenStyle, em: CGFloat) -> CTFont {
            let base = CTFontCreateCopyWithAttributes(font, em, nil, nil)
            let traits: CTFontSymbolicTraits = switch style {
            case .identifier, .italic: .italicTrait
            case .bold: .boldTrait
            default: []
            }
            return traits.isEmpty ? base : CTFontCreateCopyWithSymbolicTraits(base, em, nil, traits, traits) ?? base
        }

        private func group(_ boxes: [Box]) -> Box {
            var x: CGFloat = 0
            let drawing = boxes.map { box in
                let part = box.placed(x: x, baseline: 0)
                x += box.width
                return part
            }
            return Box(width: x, ascent: boxes.map(\.ascent).max() ?? 0, descent: boxes.map(\.descent).max() ?? 0, drawing: drawing)
        }

        private func fence(_ character: String, around body: Box, em: CGFloat) -> Box {
            let base = token(character, style: .text, em: em)
            guard !character.isEmpty, base.height > 0, body.height > base.height else { return base }
            let scale = (body.height + em * 0.1) / base.height
            let shift = (body.descent - body.ascent - (base.descent - base.ascent) * scale) / 2
            let transform = CGAffineTransform(a: 1, b: 0, c: 0, d: scale, tx: 0, ty: shift)
            return Box(width: base.width, ascent: base.ascent * scale - shift, descent: base.descent * scale + shift,
                       drawing: [.transform(base.drawing, transform)])
        }

        private func fraction(_ num: Box, _ den: Box, em: CGFloat, rule: CGFloat, compact: Bool) -> Box {
            let width = max(num.width, den.width) + em * (compact ? 0.18 : 0.25)
            let bar = -em * 0.25
            let gap = em * (compact ? 0.02 : 0.13)
            let thickness = rule * (compact ? max(0.55, em * 0.04) : max(0.7, em * 0.055))
            let up = bar - thickness / 2 - gap - num.descent
            let down = bar + thickness / 2 + gap + den.ascent
            var drawing = [num.placed(x: (width - num.width) / 2, baseline: up),
                           den.placed(x: (width - den.width) / 2, baseline: down)]
            if thickness > 0 { drawing.append(.rule(CGRect(x: 0, y: bar - thickness / 2, width: width, height: thickness))) }
            return Box(width: width, ascent: num.ascent - up, descent: max(0, down + den.descent), drawing: drawing)
        }

        private func radical(_ content: Box, degree: Box?, em: CGFloat) -> Box {
            let thickness = max(0.7, em * 0.065)
            let hook = max(em * 0.64, (degree?.width ?? 0) + em * 0.2)
            let cap = -content.ascent - em * 0.13 - thickness
            let width = hook + content.width + em * 0.13
            let baseline = cap + em * 0.34
            let stroke = [
                CGPoint(x: em * 0.04, y: -em * 0.21), CGPoint(x: hook * 0.30, y: -em * 0.29),
                CGPoint(x: hook * 0.55, y: content.descent), CGPoint(x: hook, y: cap),
                CGPoint(x: width, y: cap)
            ]
            var drawing: [Drawing] = [.stroke(stroke, thickness), content.placed(x: hook + em * 0.06, baseline: 0)]
            if let degree { drawing.append(degree.placed(x: 0, baseline: baseline)) }
            let ascent = max(-cap + thickness / 2, (degree?.ascent ?? 0) - baseline)
            return Box(width: width + thickness / 2, ascent: ascent, descent: content.descent + thickness / 2, drawing: drawing)
        }

        private func scripts(_ base: Box, lower: Box?, upper: Box?, em: CGFloat, centered: Bool) -> Box {
            let scriptWidth = max(lower?.width ?? 0, upper?.width ?? 0)
            let gap = em * 0.10
            let width = centered ? max(base.width, scriptWidth) : base.width + gap + scriptWidth
            func start(_ child: Box) -> CGFloat { centered ? (width - child.width) / 2 : base.width + gap }
            var ascent = base.ascent
            var descent = base.descent
            var drawing = [base.placed(x: centered ? (width - base.width) / 2 : 0, baseline: 0)]
            if let upper {
                let rise = centered ? base.ascent + gap + upper.descent : max(em * 0.42, base.ascent * 0.65 + upper.descent)
                drawing.append(upper.placed(x: start(upper), baseline: -rise))
                ascent = max(ascent, rise + upper.ascent)
            }
            if let lower {
                let drop = centered ? base.descent + gap + lower.ascent : max(em * 0.28, base.descent + lower.ascent - em * 0.30)
                drawing.append(lower.placed(x: start(lower), baseline: drop))
                descent = max(descent, drop + lower.descent)
            }
            return Box(width: width, ascent: ascent, descent: descent, drawing: drawing)
        }

        private func matrix(_ rows: [[Box]], em: CGFloat) -> Box {
            let count = rows.map(\.count).max() ?? 0
            var widths = [CGFloat](repeating: 0, count: count)
            for row in rows {
                for (column, box) in row.enumerated() { widths[column] = max(widths[column], box.width) }
            }
            let columnGap = em * 0.6
            let rowGap = em * 0.31
            let rowMetrics = rows.map { ($0.map(\.ascent).max() ?? 0, $0.map(\.descent).max() ?? 0) }
            let height = rowMetrics.reduce(0) { $0 + $1.0 + $1.1 } + rowGap * CGFloat(max(0, rows.count - 1))
            let width = widths.reduce(0, +) + columnGap * CGFloat(max(0, count - 1))
            let ascent = height / 2 + em * 0.23
            var top = -ascent
            var drawing: [Drawing] = []
            for (row, metrics) in zip(rows, rowMetrics) {
                var x: CGFloat = 0
                for (column, box) in row.enumerated() {
                    drawing.append(box.placed(x: x + (widths[column] - box.width) / 2, baseline: top + metrics.0))
                    x += widths[column] + columnGap
                }
                top += metrics.0 + metrics.1 + rowGap
            }
            return Box(width: width, ascent: ascent, descent: max(0, height - ascent), drawing: drawing)
        }
    }
}
