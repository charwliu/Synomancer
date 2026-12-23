import GraphicsCore

public enum CSSError: Error { case limitExceeded, invalidEnvironment, unsupported(String) }
public enum CSSColor: Sendable { case currentColor, value(ColorValue) }

public struct CSSLengthContext: Sendable {
    public let basis: Double?
    public let em, rem, ex, ch: Double
    public let viewport: Size2D

    public init(basis: Double?, em: Double, rem: Double, ex: Double, ch: Double,
                viewport: Size2D) throws {
        guard basis?.isFinite != false,
              [em, rem, ex, ch, viewport.width, viewport.height].allSatisfy({ $0.isFinite && $0 >= 0 })
        else { throw CSSError.invalidEnvironment }
        self.basis = basis
        self.em = em
        self.rem = rem
        self.ex = ex
        self.ch = ch
        self.viewport = viewport
    }
}

public struct CSSLength: Sendable {
    private let expression: CSSNumeric

    init?(_ tokens: String) {
        guard let expression = CSSNumeric(tokens, allowsViewportUnits: true) else { return nil }
        self.expression = expression
    }

    public func resolve(in context: CSSLengthContext) throws -> Double {
        try expression.resolve(in: context)
    }
}

// The cascade supplies these tokens after shorthand expansion and inheritance.
public struct CSSComputedStyle: Sendable {
    let values: [String: (tokens: String, source: String)]

    var inheritedKeys: Set<String> = []
    var ancestorDecorations: [[String: String]] = []

    @_spi(Values) public init(values: [String: (tokens: String, source: String)]) {
        self.values = values
    }

    public subscript(_ property: String) -> (tokens: String, source: String)? {
        values[property.hasPrefix("--") ? property : property.lowercased()]
    }

    public func color(_ property: String) -> CSSColor? {
        guard let tokens = self[property]?.tokens else { return nil }
        if CSSColorParser.isCurrent(tokens) { return .currentColor }
        return CSSColorParser.resolve(tokens)?.color
    }

    public func length(_ property: String) -> CSSLength? {
        self[property].flatMap { CSSLength($0.tokens) }
    }
}
