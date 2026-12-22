import Foundation

/// A typed CSS calculation whose percentages and font-relative terms resolve at the point of use.
public struct EBookCSSMeasurement {
    public enum Dimension {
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

        func factor(relative: Double, em: Double, rem: Double, viewport: CGSize?) -> Double {
            switch self {
            case .percent: relative / 100
            case .em: em
            case .rem: rem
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

    private enum Function: String {
        case min, max, clamp, mod, rem
        case sin, cos, tan, asin, acos, atan, atan2
        case pow, sqrt, hypot, log, exp, abs, sign

        func resultDimension(_ arguments: [Term]) -> Dimension? {
            let first = arguments[0].dimension
            guard arguments.allSatisfy({ $0.dimension == first }) else { return nil }
            let count = arguments.count
            switch self {
            case .min, .max, .hypot: return first
            case .clamp: return count == 3 ? first : nil
            case .mod, .rem: return count == 2 ? first : nil
            case .abs: return count == 1 ? first : nil
            case .sign: return count == 1 ? .number : nil
            case .sin, .cos, .tan: return count == 1 && (first == .number || first == .angle) ? .number : nil
            case .asin, .acos, .atan: return count == 1 && first == .number ? .angle : nil
            case .atan2: return count == 2 ? .angle : nil
            case .pow: return count == 2 && first == .number ? .number : nil
            case .sqrt, .exp: return count == 1 && first == .number ? .number : nil
            case .log: return count <= 2 && first == .number ? .number : nil
            }
        }

        func resolve(_ values: [Double]) -> Double {
            guard !values.contains(where: \.isNaN) else { return .nan }
            let first = values[0]
            switch self {
            case .min: return values.min()!
            case .max: return values.max()!
            case .clamp: return Swift.max(first, Swift.min(values[1], values[2]))
            case .mod, .rem:
                let step = values[1]
                if self == .mod, step.isInfinite, first.sign != step.sign { return .nan }
                if EBookCSSMeasurement.isWholeStep(first / step) {
                    return Double(sign: (self == .mod ? step : first).sign, exponent: 0, significand: 0)
                }
                let remainder = first.truncatingRemainder(dividingBy: step)
                if self == .rem { return remainder }
                if remainder == 0 { return Double(sign: step.sign, exponent: 0, significand: 0) }
                return remainder.isFinite && remainder.sign != step.sign ? remainder + step : remainder
            case .sin: return Foundation.sin(first)
            case .cos: return Foundation.cos(first)
            case .tan: return Foundation.tan(first)
            case .asin: return Foundation.asin(first)
            case .acos: return Foundation.acos(first)
            case .atan: return Foundation.atan(first)
            case .atan2: return Foundation.atan2(first, values[1])
            case .pow:
                return Swift.abs(first) == 1 && values[1].isInfinite ? .nan : Foundation.pow(first, values[1])
            case .sqrt: return first.squareRoot()
            case .hypot: return values.reduce(0, Foundation.hypot)
            case .log:
                if values.count == 1 { return Foundation.log(first) }
                let base = values[1]
                guard base > 0, base != 1 else { return .nan }
                return Foundation.log(first) / Foundation.log(base)
            case .exp: return Foundation.exp(first)
            case .abs: return Swift.abs(first)
            case .sign: return first == 0 ? first : (first.sign == .minus ? -1 : 1)
            }
        }
    }

    private static func isWholeStep(_ quotient: Double) -> Bool {
        guard quotient.isFinite else { return false }
        let nearest = quotient.rounded()
        // Converting CSS units to a common scale can shift an exact multiple by one representable value.
        return nearest != 0 && abs(quotient - nearest) <= min(1e-9, max(quotient.ulp, nearest.ulp))
    }

    private enum Rounding: String {
        case nearest, up, down, toZero = "to-zero"

        func resolve(_ value: Double, step: Double) -> Double {
            let step = abs(step)
            guard !value.isNaN, !step.isNaN, step != 0 else { return .nan }
            if value.isInfinite { return step.isInfinite ? .nan : value }
            if value == 0 { return value }
            if step.isInfinite {
                if self == .up, value > 0 { return .infinity }
                if self == .down, value < 0 { return -.infinity }
                return Double(sign: value.sign, exponent: 0, significand: 0)
            }
            let quotient = value / step
            if !quotient.isFinite || EBookCSSMeasurement.isWholeStep(quotient) { return value }
            let lower = quotient.rounded(.down)
            let multiple: Double = switch self {
            case .toZero: quotient.rounded(.towardZero)
            case .up: quotient.rounded(.up)
            case .down: lower
            case .nearest:
                quotient - lower >= 0.5 ? lower + 1 : lower
            }
            let rounded = multiple * step
            return rounded == 0 ? Double(sign: value.sign, exponent: 0, significand: 0) : rounded
        }
    }

    private indirect enum Value {
        case literal(Double, Unit?)
        case operation(String, Value, Value)
        case function(Function, [Value])
        case rounded(Rounding, Value, Value)

        func resolve(relative: Double, em: Double, rem: Double = 16, viewport: CGSize? = nil) -> Double {
            switch self {
            case let .literal(value, unit):
                return value * (unit?.factor(relative: relative, em: em, rem: rem, viewport: viewport) ?? 1)
            case let .operation(op, left, right):
                let lhs = left.resolve(relative: relative, em: em, rem: rem, viewport: viewport)
                let rhs = right.resolve(relative: relative, em: em, rem: rem, viewport: viewport)
                switch op {
                case "+": return lhs + rhs
                case "-": return lhs - rhs
                case "*": return lhs * rhs
                default: return lhs / rhs
                }
            case let .function(function, children):
                return function.resolve(children.map { $0.resolve(relative: relative, em: em, rem: rem, viewport: viewport) })
            case let .rounded(strategy, value, step):
                return strategy.resolve(value.resolve(relative: relative, em: em, rem: rem, viewport: viewport),
                                        step: step.resolve(relative: relative, em: em, rem: rem, viewport: viewport))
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
        pattern: #"([+-]?(?:[0-9]*\.[0-9]+|[0-9]+)(?:[eE][+-]?[0-9]+)?)([a-zA-Z]+|%)?|-?[a-zA-Z][a-zA-Z0-9-]*|[-+*/(),]"#)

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
                    guard rhs.dimension == .number || lhs.dimension == rhs.dimension,
                          rhs.value.resolve(relative: .nan, em: .nan, rem: .nan) != 0 else { return nil }
                    dimension = lhs.dimension == rhs.dimension ? .number : lhs.dimension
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
            let constant: Double? = switch token.text {
            case "pi": .pi
            case "e": Foundation.exp(1.0)
            case "infinity": .infinity
            case "-infinity": -.infinity
            case "nan": .nan
            default: nil
            }
            if let constant { return Term(value: .literal(constant, nil), dimension: .number) }
            guard next?.separated == false, take("(") else { return nil }
            if token.text == "round" { return rounded(depth: depth + 1) }
            guard let function = Function(rawValue: token.text), let first = sum(depth: depth + 1) else { return nil }
            var terms = [first]
            while take(",") {
                guard let term = sum(depth: depth + 1) else { return nil }
                terms.append(term)
            }
            guard take(")"), let dimension = function.resultDimension(terms) else { return nil }
            return Term(value: .function(function, terms.map(\.value)), dimension: dimension)
        }

        mutating func rounded(depth: Int) -> Term? {
            var strategy = Rounding.nearest
            if let token = next, let explicit = Rounding(rawValue: token.text) {
                index += 1
                guard take(",") else { return nil }
                strategy = explicit
            }
            guard let value = sum(depth: depth) else { return nil }
            let step: Value
            if take(",") {
                guard let interval = sum(depth: depth), interval.dimension == value.dimension else { return nil }
                step = interval.value
            } else {
                guard value.dimension == .number else { return nil }
                step = .literal(1, nil)
            }
            guard take(")") else { return nil }
            return Term(value: .rounded(strategy, value.value, step), dimension: value.dimension)
        }
    }

    private let value: Value
    private let nonnegative: Bool

    public init?(_ source: String, dimension: Dimension = .length, nonnegative: Bool = false, allowsViewportUnits: Bool = false) {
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
                if unit == .percent, dimension != .length {
                    term = Term(value: .literal(number / 100, nil), dimension: .percentage)
                } else {
                    term = Term(value: .literal(number, unit), dimension: unit?.dimension ?? .number)
                }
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
            guard ["calc", "round"].contains(tokens[0].text) || Function(rawValue: tokens[0].text) != nil else { return nil }
            var parser = Parser(tokens: tokens)
            guard let term = parser.primary(depth: 0), parser.next == nil, term.dimension == dimension else { return nil }
            value = term.value
        }
        self.nonnegative = nonnegative
    }

    public static func numberOrPercentage(_ source: String, nonnegative: Bool = false) -> CGFloat? {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let percentage = value.hasSuffix("%")
        if let number = Double(percentage ? String(value.dropLast()) : value), number.isFinite {
            guard !nonnegative || number >= 0 else { return nil }
            return CGFloat(number / (percentage ? 100 : 1))
        }
        let amount = Self(value, dimension: .number, nonnegative: nonnegative)
            ?? Self(value, dimension: .percentage, nonnegative: nonnegative)
        return amount?.resolve(relative: 1, em: 0)
    }

    public func resolve(relative: CGFloat, em: CGFloat, rem: CGFloat = 16, viewport: CGSize? = nil) -> CGFloat {
        let result = value.resolve(relative: Double(relative), em: Double(em), rem: Double(rem), viewport: viewport)
        if result.isNaN { return 0 }
        return CGFloat(min(1_000_000, max(nonnegative ? 0 : -1_000_000, result)))
    }
}
