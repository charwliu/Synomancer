@_exported import SwiftMathCore
import CoreText
import Foundation

public struct NoteMathFonts {
    @MainActor public static let bundled = Self()

    private enum Variant: String, CaseIterable {
        case roman = "cmunrm"
        case italic = "cmunti"
        case bold = "cmunbx"
        case boldItalic = "cmunbi"
        case symbols = "latinmodern-math"
    }

    private struct Face {
        let font: CTFont
        let characters: CFCharacterSet

        init?(_ url: URL) {
            guard let data = try? Data(contentsOf: url),
                  let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
                  let descriptor = descriptors.first else { return nil }
            font = CTFontCreateWithFontDescriptor(descriptor, 17, nil)
            characters = CTFontCopyCharacterSet(font)
        }

        func covering(_ text: String, size: CGFloat) -> CTFont? {
            guard text.unicodeScalars.allSatisfy({ CFCharacterSetIsLongCharacterMember(characters, $0.value) }) else {
                return nil
            }
            return CTFontCreateCopyWithAttributes(font, size, nil, nil)
        }
    }

    private let faces: [Variant: Face]

    public init(resources: URL? = Bundle.main.url(forResource: "ReaderMathFonts", withExtension: "bundle")) {
        faces = Dictionary(uniqueKeysWithValues: Variant.allCases.compactMap { variant in
            guard let resources,
                  let face = Face(resources.appendingPathComponent("\(variant.rawValue).otf")) else { return nil }
            return (variant, face)
        })
    }

    public func font(for text: String, style: EBookMathExpression.TokenStyle, size: CGFloat, bold: Bool) -> CTFont? {
        let italic = style == .identifier || style == .italic
        let variant: Variant = switch (bold || style == .bold, italic) {
        case (false, false): .roman
        case (false, true): .italic
        case (true, false): .bold
        case (true, true): .boldItalic
        }
        return faces[variant]?.covering(text, size: size) ?? faces[.symbols]?.covering(text, size: size)
    }
}
