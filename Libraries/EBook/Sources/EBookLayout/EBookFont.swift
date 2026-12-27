import CoreText
import Foundation

// Shared attributed-string keys. Only the native backend stores platform
// font and paragraph objects. HB metadata uses separate keys.
extension NSAttributedString.Key {
    static let ebookKern = Self(kCTKernAttributeName as String)
    static let ebookTracking = Self(kCTTrackingAttributeName as String)
    static let ebookLanguage = Self(kCTLanguageAttributeName as String)
    static let ebookForeground = Self(kCTForegroundColorAttributeName as String)
    static let ebookUnderline = Self(kCTUnderlineStyleAttributeName as String)
    static let ebookVertical = Self(kCTVerticalFormsAttributeName as String)
}

enum EBookFont {
    case native(CTFont)
    case hb(EBookHBFont)

    init(_ value: Any) {
        if let font = value as? EBookHBFont { self = .hb(font) }
        else { self = .native(value as! CTFont) }
    }

    static func read(_ attributes: [NSAttributedString.Key: Any]) -> EBookFont? {
        (attributes[.ebookHBFont] ?? attributes[.init(kCTFontAttributeName as String)]).map(Self.init)
    }

    static func read(_ text: NSAttributedString, at index: Int) -> EBookFont? {
        guard index >= 0, index < text.length else { return nil }
        return read(text.attributes(at: index, effectiveRange: nil))
    }

    func apply(to attributes: inout [NSAttributedString.Key: Any]) {
        switch self {
        case .native(let font): attributes[.init(kCTFontAttributeName as String)] = font
        case .hb(let font): attributes[.ebookHBFont] = font
        }
    }

    func resized(_ size: CGFloat) -> Self {
        switch self {
        case .native(let font): .native(CTFontCreateCopyWithAttributes(font, size, nil, nil))
        case .hb(let font): .hb(font.resized(size))
        }
    }

    var size: CGFloat {
        switch self {
        case .native(let font): CTFontGetSize(font)
        case .hb(let font): font.size
        }
    }

    var ascent: CGFloat {
        switch self {
        case .native(let font): CTFontGetAscent(font)
        case .hb(let font): font.size * (font.metrics?.ascent ?? 0.8)
        }
    }

    var descent: CGFloat {
        switch self {
        case .native(let font): CTFontGetDescent(font)
        case .hb(let font): font.size * (font.metrics?.descent ?? 0.2)
        }
    }

    var leading: CGFloat {
        switch self {
        case .native(let font): CTFontGetLeading(font)
        case .hb(let font): font.size * (font.metrics?.leading ?? 0)
        }
    }

    var xHeight: CGFloat {
        switch self {
        case .native(let font): CTFontGetXHeight(font)
        case .hb(let font): font.size * (font.metrics?.xHeight ?? 0.5)
        }
    }
}
