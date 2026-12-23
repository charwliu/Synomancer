@_spi(Values) import CSS
import CoreGraphics

/// The reader keeps the source transfer function when passing colors to Core Graphics.
enum EBookCSSColor {
    typealias Perceptual = CSSColorParser.Perceptual

    static func isCurrent(_ source: String?) -> Bool { CSSColorParser.isCurrent(source) }

    static func perceptual(_ source: String) -> Perceptual? { CSSColorParser.perceptual(source) }

    static func resolve(_ source: String?) -> CGColor? {
        CSSColorParser.resolve(source).flatMap(makeColor)
    }

    static func makeColor(_ channels: CSSColorParser.Channels) -> CGColor? {
        let c = channels.rgba
        let name: CFString
        switch channels.space {
        case .sRGB: return CGColor(srgbRed: c.x, green: c.y, blue: c.z, alpha: c.w)
        case .extendedSRGB: name = CGColorSpace.extendedSRGB
        case .linearSRGB: name = CGColorSpace.extendedLinearSRGB
        case .displayP3: name = CGColorSpace.extendedDisplayP3
        case .linearP3: name = CGColorSpace.extendedLinearDisplayP3
        }
        guard let space = CGColorSpace(name: name) else { return nil }
        return CGColor(colorSpace: space, components: [c.x, c.y, c.z, c.w])
    }
}
