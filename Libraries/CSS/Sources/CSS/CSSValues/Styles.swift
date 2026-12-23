import GraphicsCore

public struct CSSFont: Sendable {
    public let request: FontRequest
    public let lineHeight: Double?
}
public struct CSSGradient: Sendable {
    public let repeating: Bool
    let function: String
    let body: String
}
public enum CSSImage: Sendable {
    case gradient(CSSGradient)
    case url(reference: String, base: String)
}
public enum CSSBox: Sendable { case border, padding, content }
public enum CSSRepeat: Sendable { case none, tile, round, space }
public struct CSSBackgroundLayer: Sendable {
    public let image: CSSImage
    public let origin, clip: CSSBox
    public let horizontal, vertical: CSSRepeat
    let position: BackgroundPosition
    let size: BackgroundSize
}
public struct CSSBackground: Sendable {
    public let color: CSSColor
    public let layers: [CSSBackgroundLayer]
}
public enum CSSLineStyle: Sendable { case none, hidden, solid, double, dotted, dashed, groove, ridge, inset, outset }
public struct CSSBorderEdge: Sendable {
    public let width: CSSLength
    public let color: CSSColor
    public let style: CSSLineStyle
}
public struct CSSBorder: Sendable {
    public let top, right, bottom, left: CSSBorderEdge
    let corners: [(CSSLength, CSSLength)]
}
public enum CSSDecorationLine: Hashable, Sendable { case underline, overline, lineThrough }
public enum CSSDecorationStyle: Sendable { case solid, double, dotted, dashed, wavy }
public struct CSSTextDecoration: Sendable {
    public let lines: Set<CSSDecorationLine>
    public let style: CSSDecorationStyle
    public let color: CSSColor
    public let thickness, offset: CSSLength?
}

extension CSSLengthContext {
    func relative(to basis: Double, em: Double? = nil) throws -> Self {
        try Self(basis: basis, em: em ?? self.em, rem: rem, ex: ex, ch: ch, viewport: viewport)
    }
}

extension CSSColor {
    init?(_ token: String) {
        if CSSColorParser.isCurrent(token) { self = .currentColor }
        else if let value = CSSColorParser.resolve(token)?.color { self = value }
        else { return nil }
    }
}

extension CSSComputedStyle {
    func token(_ key: String) -> String {
        self[key]?.tokens ?? CSSSyntax.defaults[key] ?? ""
    }

    func requiredColor(_ key: String, fallback: String = "currentColor") throws -> CSSColor {
        let value = self[key]?.tokens ?? fallback
        guard let color = CSSColor(value) else { throw CSSError.unsupported(value) }
        return color
    }
}

extension CSSSyntax {
    static let sides = ["top", "right", "bottom", "left"]
    static let borderParts = ["width", "style", "color"]
    static let defaults: [String: String] = {
        var result = backgroundInitial
        result.merge(fontInitial) { a, _ in a }
        result.merge(decorationInitial) { a, _ in a }
        result["text-underline-offset"] = "auto"
        for key in corners { result[key] = "0px" }
        for side in sides {
            result["border-\(side)-width"] = "medium"
            result["border-\(side)-style"] = "none"
            result["border-\(side)-color"] = "currentColor"
        }
        return result
    }()

    static let shorthandKeys: [String: [String]] = {
        var keys = ["background": Array(backgroundInitial.keys), "font": Array(fontInitial.keys),
                    "text-decoration": Array(decorationInitial.keys), "border-radius": corners]
        for part in borderParts { keys["border-\(part)"] = sides.map { "border-\($0)-\(part)" } }
        for side in sides { keys["border-\(side)"] = borderParts.map { "border-\(side)-\($0)" } }
        keys["border"] = sides.flatMap { side in borderParts.map { "border-\(side)-\($0)" } }
        return keys
    }()

    static func longhands(_ key: String, _ value: String) -> [String: String] {
        switch key {
        case "border-radius": return radiusDeclarations(value)
        case "background":
            return backgroundDeclarations(value, acceptsPosition: { BackgroundPosition($0) != nil }, image: isImage)
        case "font": return fontDeclarations(value)
        case "text-decoration": return decorationDeclarations(value)
        default: return borderDeclarations(key, value: value) ?? [:]
        }
    }

    static func isColor(_ value: String) -> Bool {
        CSSColorParser.isCurrent(value) || CSSColorParser.resolve(value) != nil
    }

    public static func typographyDeclarations(_ key: String, value: String, pending: Bool) -> [String: String] {
        guard key == "font" || key == "text-decoration", let targets = shorthandKeys[key] else { return [:] }
        if pending || wide(value) { return Dictionary(uniqueKeysWithValues: targets.map { ($0, value) }) }
        return longhands(key, value)
    }

    public static let borderKeys = shorthandKeys.filter { $0.key.hasPrefix("border") && $0.key != "border-radius" }

    static func wide(_ value: String) -> Bool {
        ["inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased())
    }
}
