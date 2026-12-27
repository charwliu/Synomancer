#if !EBOOK_HB_ONLY
import CoreText
#else
import CoreGraphics
#endif
import Foundation

// Shared attributed-string keys. Only the native backend stores platform
// font and paragraph objects. HB metadata uses separate keys.
extension NSAttributedString.Key {
    static let ebookKern = Self(TextAttribute.kern as String)
    static let ebookTracking = Self(TextAttribute.tracking as String)
    static let ebookLanguage = Self(TextAttribute.language as String)
    static let ebookForeground = Self(TextAttribute.foregroundColor as String)
    static let ebookUnderline = Self(TextAttribute.underlineStyle as String)
    static let ebookVertical = Self(TextAttribute.verticalForms as String)
}

enum EBookFont {
    #if !EBOOK_HB_ONLY
    case native(CTFont)
    #endif
    case hb(EBookHBFont)

    init(_ value: Any) {
        #if !EBOOK_HB_ONLY
        if let font = value as? EBookHBFont { self = .hb(font) }
        else { self = .native(value as! CTFont) }
        #else
        self = .hb(value as! EBookHBFont)
        #endif
    }

    static func read(_ attributes: [NSAttributedString.Key: Any]) -> EBookFont? {
        (attributes[.ebookHBFont] ?? attributes[.init(TextAttribute.font as String)]).map(Self.init)
    }

    static func read(_ text: NSAttributedString, at index: Int) -> EBookFont? {
        guard index >= 0, index < text.length else { return nil }
        return read(text.attributes(at: index, effectiveRange: nil))
    }

    func apply(to attributes: inout [NSAttributedString.Key: Any]) {
        switch self {
        #if !EBOOK_HB_ONLY
        case .native(let font): attributes[.init(TextAttribute.font as String)] = font
        #endif
        case .hb(let font): attributes[.ebookHBFont] = font
        }
    }

    func resized(_ size: CGFloat) -> Self {
        switch self {
        #if !EBOOK_HB_ONLY
        case .native(let font): .native(CTFontCreateCopyWithAttributes(font, size, nil, nil))
        #endif
        case .hb(let font): .hb(font.resized(size))
        }
    }

    var size: CGFloat {
        switch self {
        #if !EBOOK_HB_ONLY
        case .native(let font): CTFontGetSize(font)
        #endif
        case .hb(let font): font.size
        }
    }

    var ascent: CGFloat {
        switch self {
        #if !EBOOK_HB_ONLY
        case .native(let font): CTFontGetAscent(font)
        #endif
        case .hb(let font): font.size * (font.metrics?.ascent ?? 0.8)
        }
    }

    var descent: CGFloat {
        switch self {
        #if !EBOOK_HB_ONLY
        case .native(let font): CTFontGetDescent(font)
        #endif
        case .hb(let font): font.size * (font.metrics?.descent ?? 0.2)
        }
    }

    var leading: CGFloat {
        switch self {
        #if !EBOOK_HB_ONLY
        case .native(let font): CTFontGetLeading(font)
        #endif
        case .hb(let font): font.size * (font.metrics?.leading ?? 0)
        }
    }

    var xHeight: CGFloat {
        switch self {
        #if !EBOOK_HB_ONLY
        case .native(let font): CTFontGetXHeight(font)
        #endif
        case .hb(let font): font.size * (font.metrics?.xHeight ?? 0.5)
        }
    }
}
