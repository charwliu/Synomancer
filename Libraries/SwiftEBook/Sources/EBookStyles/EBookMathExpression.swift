import PublicationCore
import Foundation

public struct EBookFormula: Sendable {
    public let range: Range<Int>
    public let display: Bool
    public let expression: EBookMathExpression?
    public let fallbackImage: EBookReference?
    public let description: String
}

public indirect enum EBookMathExpression: Sendable {
    public enum TokenStyle: Equatable, Sendable { case text, identifier, bold, italic, operation }
    public enum FractionStyle: Sendable { case automatic, compact, standard, display }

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

    public static func parse(_ root: EBookMarkup.Node) throws -> Self? {
        var parser = Parser()
        return try parser.read(root, depth: 0)
    }

    public var linearText: String {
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

        mutating func read(_ node: EBookMarkup.Node, depth: Int) throws -> EBookMathExpression? {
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
                var rows: [[EBookMathExpression]] = []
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
                var group: [EBookMathExpression] = [.token(node.attributes["open"] ?? "(", .text)]
                for (index, value) in contents.enumerated() {
                    if index > 0, !separators.isEmpty { group.append(.token(String(separators[min(index - 1, separators.count - 1)]), .operation)) }
                    group.append(value)
                }
                group.append(.token(node.attributes["close"] ?? ")", .text))
                return .group(group)
            default: return nil
            }
        }

        private mutating func parseChildren(_ children: [EBookMarkup.Node], depth: Int) throws -> [EBookMathExpression]? {
            var result: [EBookMathExpression] = []
            for child in children {
                guard let expression = try read(child, depth: depth + 1) else { return nil }
                result.append(expression)
            }
            return result
        }
    }
}

/// Draws a formula in page coordinates. A box's origin is on its baseline.
