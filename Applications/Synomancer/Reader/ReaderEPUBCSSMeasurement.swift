import Foundation

/// A typed CSS calculation whose percentages and font-relative terms resolve at the point of use.
struct ReaderEPUBCSSMeasurement {
    enum Dimension {
        case length, angle, number, percentage
    }

    private enum Unit: String {
        case px, pt, em, rem, pc, inch = "in", cm, mm, q, percent = "%"
        case vw, vh, vi, vb, vmin, vmax
        case deg, rad, grad, turn

        static func parse(_ source: String, allowsViewportUnits: Bool) -> Unit? {
            let name = allowsViewportUnits && ["s", "l", "d"].contains(String(source.prefix(1))) && source.dropFirst().hasPrefix("v")
                ? String(source.dropFirst()) : source
            guard let unit = Unit(rawValue: name), allowsViewportUnits || !unit.rawValue.hasPrefix("v") else { return nil }
            return unit
        }

        var dimension: Dimension {
            switch self {
            case .deg, .rad, .grad, .turn: .angle
            default: .length
            }
        }

        func factor(relative: Double, em: Double, viewport: CGSize?) -> Double {
            switch self {
            case .percent: relative / 100
            case .em: em
            case .rem: 16
            case .pt: 4 / 3
            case .pc: 16
            case .inch: 96
            case .cm: 96 / 2.54
            case .mm: 96 / 25.4
            case .q: 96 / 101.6
            // Fixed pages have a single intrinsic viewport and a horizontal inline axis.
            case .vw, .vi: viewport.map { Double($0.width) / 100 } ?? .nan
            case .vh, .vb: viewport.map { Double($0.height) / 100 } ?? .nan
            case .vmin: viewport.map { Double(min($0.width, $0.height)) / 100 } ?? .nan
            case .vmax: viewport.map { Double(max($0.width, $0.height)) / 100 } ?? .nan
            case .deg: .pi / 180
            case .grad: .pi / 200
            case .turn: 2 * .pi
            case .px, .rad: 1
            }
        }
    }

    private enum Comparison: String {
        case min, max, clamp
    }

    private indirect enum Value {
        case literal(Double, Unit?)
        case operation(String, Value, Value)
        case comparison(Comparison, [Value])

        func resolve(relative: Double, em: Double, viewport: CGSize? = nil) -> Double {
            switch self {
            case let .literal(value, unit):
                return value * (unit?.factor(relative: relative, em: em, viewport: viewport) ?? 1)
            case let .operation(op, left, right):
                let lhs = left.resolve(relative: relative, em: em, viewport: viewport)
                let rhs = right.resolve(relative: relative, em: em, viewport: viewport)
                switch op {
                case "+": return lhs + rhs
                case "-": return lhs - rhs
                case "*": return lhs * rhs
                default: return lhs / rhs
                }
            case let .comparison(comparison, children):
                let values = children.map { $0.resolve(relative: relative, em: em, viewport: viewport) }
                guard !values.contains(where: \.isNaN) else { return .nan }
                switch comparison {
                case .min: return values.min()!
                case .max: return values.max()!
                case .clamp: return max(values[0], min(values[1], values[2]))
                }
            }
        }
    }

    private struct Term {
        let value: Value
        let dimension: Dimension
    }

    private struct Token {
        let text: String
        let term: Term?
        let separated: Bool
    }

    private static let tokenPattern = try! NSRegularExpression(
        pattern: #"([+-]?(?:[0-9]*\.[0-9]+|[0-9]+)(?:[eE][+-]?[0-9]+)?)([a-zA-Z]+|%)?|[a-zA-Z]+|[-+*/(),]"#)

    private struct Parser {
        let tokens: [Token]
        var index = 0

        var next: Token? { index < tokens.count ? tokens[index] : nil }

        mutating func take(_ text: String) -> Bool {
            guard next?.text == text else { return false }
            index += 1
            return true
        }

        mutating func sum(depth: Int) -> Term? {
            guard var lhs = product(depth: depth) else { return nil }
            while let token = next, token.text == "+" || token.text == "-" {
                index += 1
                guard token.separated, next?.separated == true, let rhs = product(depth: depth),
                      lhs.dimension == rhs.dimension else { return nil }
                lhs = Term(value: .operation(token.text, lhs.value, rhs.value), dimension: lhs.dimension)
            }
            return lhs
        }

        mutating func product(depth: Int) -> Term? {
            guard var lhs = primary(depth: depth) else { return nil }
            while let token = next, token.text == "*" || token.text == "/" {
                index += 1
                guard let rhs = primary(depth: depth) else { return nil }
                let dimension: Dimension
                if token.text == "/" {
                    guard rhs.dimension == .number else { return nil }
                    let divisor = rhs.value.resolve(relative: 0, em: 0)
                    guard divisor.isFinite, divisor != 0 else { return nil }
                    dimension = lhs.dimension
                } else {
                    guard lhs.dimension == .number || rhs.dimension == .number else { return nil }
                    dimension = lhs.dimension == .number ? rhs.dimension : lhs.dimension
                }
                lhs = Term(value: .operation(token.text, lhs.value, rhs.value), dimension: dimension)
            }
            return lhs
        }

        mutating func primary(depth: Int) -> Term? {
            guard depth < 24, let token = next else { return nil }
            index += 1
            if let term = token.term { return term }
            if token.text == "(" || token.text == "calc" {
                if token.text == "calc" {
                    guard next?.separated == false, take("(") else { return nil }
                }
                guard let term = sum(depth: depth + 1), take(")") else { return nil }
                return term
            }
            guard let comparison = Comparison(rawValue: token.text), next?.separated == false, take("("),
                  let first = sum(depth: depth + 1) else { return nil }
            var terms = [first.value]
            while take(",") {
                guard let term = sum(depth: depth + 1), term.dimension == first.dimension else { return nil }
                terms.append(term.value)
            }
            guard take(")"), comparison != .clamp || terms.count == 3 else { return nil }
            return Term(value: .comparison(comparison, terms), dimension: first.dimension)
        }
    }

    private let value: Value
    private let nonnegative: Bool

    init?(_ source: String, dimension: Dimension = .length, nonnegative: Bool = false, allowsViewportUnits: Bool = false) {
        guard source.utf8.count <= 4096 else { return nil }
        let text = source as NSString
        let matches = Self.tokenPattern.matches(in: source, range: NSRange(location: 0, length: text.length))
        guard !matches.isEmpty, matches.count <= 256 else { return nil }
        var tokens: [Token] = []
        var end = 0
        for match in matches {
            let gap = text.substring(with: NSRange(end..<match.range.location))
            guard gap.allSatisfy(\.isWhitespace) else { return nil }
            let name = text.substring(with: match.range).lowercased()
            let term: Term?
            if match.range(at: 1).location != NSNotFound {
                guard let number = Double(text.substring(with: match.range(at: 1))), number.isFinite,
                      abs(number) <= 1_000_000 else { return nil }
                let unit: Unit?
                if match.range(at: 2).location == NSNotFound { unit = nil }
                else {
                    guard let parsed = Unit.parse(text.substring(with: match.range(at: 2)).lowercased(),
                                                  allowsViewportUnits: allowsViewportUnits) else { return nil }
                    unit = parsed
                }
                let tokenDimension: Dimension
                if unit == .percent, dimension == .percentage || dimension == .number {
                    tokenDimension = .percentage
                } else {
                    tokenDimension = unit?.dimension ?? .number
                }
                term = Term(value: .literal(number, unit), dimension: tokenDimension)
            } else { term = nil }
            tokens.append(Token(text: name, term: term, separated: !gap.isEmpty))
            end = NSMaxRange(match.range)
        }
        guard text.substring(from: end).allSatisfy(\.isWhitespace) else { return nil }
        if tokens.count == 1, let literal = tokens[0].term {
            guard case let .literal(number, _) = literal.value, !nonnegative || number >= 0,
                  literal.dimension == dimension || (literal.dimension == .number && number == 0 && dimension == .length) else { return nil }
            value = literal.value
        } else {
            guard tokens[0].text == "calc" || Comparison(rawValue: tokens[0].text) != nil else { return nil }
            var parser = Parser(tokens: tokens)
            guard let term = parser.primary(depth: 0), parser.next == nil, term.dimension == dimension else { return nil }
            value = term.value
        }
        self.nonnegative = nonnegative
    }

    static func numberOrPercentage(_ source: String, nonnegative: Bool = false) -> CGFloat? {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let percentage = value.hasSuffix("%")
        if let number = Double(percentage ? String(value.dropLast()) : value), number.isFinite {
            guard !nonnegative || number >= 0 else { return nil }
            return CGFloat(number / (percentage ? 100 : 1))
        }
        let dimension: Dimension = value.contains("%") ? .percentage : .number
        return Self(value, dimension: dimension, nonnegative: nonnegative)?.resolve(relative: 1, em: 0)
    }

    func resolve(relative: CGFloat, em: CGFloat, viewport: CGSize? = nil) -> CGFloat {
        let result = value.resolve(relative: Double(relative), em: Double(em), viewport: viewport)
        if result.isNaN { return 0 }
        return CGFloat(min(1_000_000, max(nonnegative ? 0 : -1_000_000, result)))
    }
}
