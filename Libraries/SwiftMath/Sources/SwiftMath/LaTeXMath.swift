import SwiftMathCore
import Foundation

/// Parses the supported LaTeX math syntax into the same boxes used by EPUB MathML.
public enum LaTeXMath {
    public static func expression(_ source: String, display: Bool) -> EBookMathExpression? {
        guard source.utf8.count <= 8192 else { return nil }
        var parser = Parser(input: Array(source), display: display)
        guard let result = try? parser.sequence(), parser.current == nil else { return nil }
        return result
    }

    private enum InvalidMath: Error { case syntax }

    private struct Parser {
        typealias Expression = EBookMathExpression

        let input: [Character]
        let display: Bool
        var index = 0
        var remaining = 2048
        var depth = 0

        var current: Character? { index < input.count ? input[index] : nil }

        mutating func sequence(ending: Character? = nil, matrix: Bool = false, right: Bool = false) throws -> Expression {
            guard depth < 48 else { throw InvalidMath.syntax }
            depth += 1
            defer { depth -= 1 }
            var nodes: [Expression] = []
            skipSpace()
            while let character = current, character != ending {
                if matrix && (character == "&" || hasControl("\\") || hasControl("end")) { break }
                if right && hasControl("right") { break }
                nodes.append(try scriptedAtom())
                skipSpace()
            }
            guard !nodes.isEmpty else { throw InvalidMath.syntax }
            return nodes.count == 1 ? nodes[0] : .group(nodes)
        }

        mutating func scriptedAtom() throws -> Expression {
            let largeOperator = ["sum", "prod", "coprod", "bigcup", "bigcap", "lim"].contains { hasControl($0) }
            let integral = ["int", "iint", "iiint", "oint"].contains { hasControl($0) }
            let base = try atom()
            skipSpace()
            var limits = display && largeOperator
            if (largeOperator || integral) && (hasControl("limits") || hasControl("nolimits")) {
                limits = try command() == "limits"
                skipSpace()
            }
            var lower: Expression?
            var upper: Expression?
            while let marker = current, marker == "_" || marker == "^" {
                index += 1
                if marker == "_" && lower == nil { lower = try argument() }
                else if marker == "^" && upper == nil { upper = try argument() }
                else { throw InvalidMath.syntax }
                skipSpace()
            }
            guard lower != nil || upper != nil else { return base }
            return limits ? .limits(base, below: lower, above: upper) : .script(base, sub: lower, sup: upper)
        }

        mutating func argument() throws -> Expression {
            skipSpace()
            return try atom()
        }

        mutating func atom() throws -> Expression {
            remaining -= 1
            guard remaining >= 0, depth < 48, let character = current else { throw InvalidMath.syntax }
            depth += 1
            defer { depth -= 1 }
            if consume("{") {
                let contents = try sequence(ending: "}")
                try require("}")
                return contents
            }
            if character == "\\" { return try control() }
            guard !"}^_&$%#~".contains(character) else { throw InvalidMath.syntax }
            index += 1
            if character.isLetter { return .token(String(character), .identifier) }
            if character == "-" { return .token("−", .operation) }
            return .token(String(character), "+=<>±×÷≤≥≈∈∉∼".contains(character) ? .operation : .text)
        }

        mutating func control() throws -> Expression {
            let name = try command()
            switch name {
            case "frac", "dfrac", "tfrac":
                let style: Expression.FractionStyle = switch name {
                case "tfrac": .compact
                case "dfrac": .display
                default: .standard
                }
                let numerator = try argument()
                return .fraction(numerator, try argument(), rule: 1, style: style)
            case "sqrt":
                skipSpace()
                var degree: Expression?
                if consume("[") {
                    degree = try sequence(ending: "]")
                    try require("]")
                }
                return .radical(try argument(), index: degree)
            case "bar", "overline":
                return .overline(try argument())
            case "text", "mathrm", "operatorname":
                return .token(try literalGroup(), .text)
            case "mathbf", "mathit":
                return .token(try literalGroup(), name == "mathbf" ? .bold : .italic)
            case "begin":
                return try matrix(named: literalGroup())
            case "left":
                let left = try delimiter()
                let contents = try sequence(right: true)
                guard try command() == "right" else { throw InvalidMath.syntax }
                return .fenced(contents, open: left, close: try delimiter())
            case ",", ":", ";", " ", "quad", "qquad":
                let spacing: CGFloat = switch name {
                case ",": 1 / 6
                case ":": 2 / 9
                case ";", " ": 1 / 3
                case "quad": 1
                default: 2
                }
                return .space(spacing)
            case "{", "}", "_", "$", "#", "%", "&": return .token(name, .text)
            case "sin", "cos", "tan", "cot", "log", "ln", "exp", "min", "max", "lim", "det", "gcd":
                return .token(name, .text)
            default:
                if let identifier = Self.identifiers[name] { return .token(identifier, .identifier) }
                if let symbol = Self.symbols[name] { return .token(symbol, .operation) }
                throw InvalidMath.syntax
            }
        }

        mutating func matrix(named name: String) throws -> Expression {
            guard let enclosing = Self.matrixDelimiters[name] else { throw InvalidMath.syntax }
            var rows: [[Expression]] = []
            var row: [Expression] = []
            while true {
                row.append(try sequence(matrix: true))
                if consume("&") { continue }
                rows.append(row)
                row.removeAll(keepingCapacity: true)
                if hasControl("\\") {
                    _ = try command()
                    skipSpace()
                    if !hasControl("end") { continue }
                }
                guard try command() == "end", try literalGroup() == name else { throw InvalidMath.syntax }
                break
            }
            guard let width = rows.first?.count, rows.allSatisfy({ $0.count == width }) else { throw InvalidMath.syntax }
            let matrix = Expression.matrix(rows)
            guard !enclosing.0.isEmpty else { return matrix }
            return .fenced(matrix, open: enclosing.0, close: enclosing.1)
        }

        mutating func delimiter() throws -> String {
            skipSpace()
            if consume(".") { return "" }
            if let character = current, "()[]|⟨⟩".contains(character) {
                index += 1
                return String(character)
            }
            let name = try command()
            switch name {
            case "{", "}": return name
            case "langle": return "⟨"
            case "rangle": return "⟩"
            case "vert", "lvert", "rvert": return "|"
            case "|", "Vert", "lVert", "rVert": return "‖"
            default: throw InvalidMath.syntax
            }
        }

        mutating func literalGroup() throws -> String {
            skipSpace()
            try require("{")
            var result = ""
            while let character = current, character != "}" {
                guard character != "{" else { throw InvalidMath.syntax }
                if character == "\\" {
                    let escaped = try command()
                    guard escaped.count == 1, "{}_#$%& ".contains(escaped) else { throw InvalidMath.syntax }
                    result.append(escaped)
                } else {
                    result.append(character)
                    index += 1
                }
            }
            try require("}")
            guard !result.isEmpty else { throw InvalidMath.syntax }
            return result
        }

        func hasControl(_ name: String) -> Bool {
            guard current == "\\", input[(index + 1)...].starts(with: name) else { return false }
            let end = index + 1 + name.count
            return name.first?.isLetter != true || end == input.count || !Self.isCommandLetter(input[end])
        }

        mutating func command() throws -> String {
            try require("\\")
            guard let first = current else { throw InvalidMath.syntax }
            index += 1
            if !Self.isCommandLetter(first) { return String(first) }
            let start = index - 1
            while let character = current, Self.isCommandLetter(character) { index += 1 }
            return String(input[start..<index])
        }

        private static func isCommandLetter(_ character: Character) -> Bool { character.isASCII && character.isLetter }

        mutating func skipSpace() {
            while current?.isWhitespace == true { index += 1 }
        }

        mutating func consume(_ character: Character) -> Bool {
            guard current == character else { return false }
            index += 1
            return true
        }

        mutating func require(_ character: Character) throws {
            guard consume(character) else { throw InvalidMath.syntax }
        }

        private static let matrixDelimiters = [
            "matrix": ("", ""), "pmatrix": ("(", ")"), "bmatrix": ("[", "]"),
            "Bmatrix": ("{", "}"), "vmatrix": ("|", "|"), "Vmatrix": ("‖", "‖")
        ]

        private static let identifiers = [
            "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ϵ", "varepsilon": "ε",
            "zeta": "ζ", "eta": "η", "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ",
            "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π", "varpi": "ϖ", "rho": "ρ",
            "sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ", "phi": "ϕ", "varphi": "φ",
            "chi": "χ", "psi": "ψ", "omega": "ω", "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ",
            "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω"
        ]

        private static let symbols = [
            "sum": "∑", "prod": "∏", "coprod": "∐", "int": "∫", "iint": "∬", "iiint": "∭", "oint": "∮",
            "bigcup": "⋃", "bigcap": "⋂", "cup": "∪", "cap": "∩", "in": "∈", "notin": "∉",
            "subset": "⊂", "subseteq": "⊆", "supseteq": "⊇", "emptyset": "∅", "infty": "∞",
            "pm": "±", "mp": "∓", "times": "×", "cdot": "⋅", "div": "÷", "le": "≤", "leq": "≤", "ge": "≥",
            "geq": "≥", "ne": "≠", "neq": "≠", "approx": "≈", "equiv": "≡", "sim": "∼",
            "to": "→", "rightarrow": "→", "leftarrow": "←", "leftrightarrow": "↔", "Rightarrow": "⇒",
            "partial": "∂", "nabla": "∇", "ell": "ℓ", "ldots": "…", "cdots": "⋯", "vdots": "⋮", "ddots": "⋱"
        ]
    }
}
