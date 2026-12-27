import CoreGraphics
import Foundation

// Shared attributed-string keys for HarfBuzz layout.
extension NSAttributedString.Key {
    static let ebookKern = Self(TextAttribute.kern as String)
    static let ebookTracking = Self(TextAttribute.tracking as String)
    static let ebookLanguage = Self(TextAttribute.language as String)
    static let ebookForeground = Self(TextAttribute.foregroundColor as String)
    static let ebookUnderline = Self(TextAttribute.underlineStyle as String)
    static let ebookVertical = Self(TextAttribute.verticalForms as String)
}

enum EBookFont {
    case hb(EBookHBFont)

    static func read(_ attributes: [NSAttributedString.Key: Any]) -> EBookFont? {
        (attributes[.ebookHBFont] as? EBookHBFont).map(Self.hb)
    }

    static func read(_ text: NSAttributedString, at index: Int) -> EBookFont? {
        guard index >= 0, index < text.length else { return nil }
        return read(text.attributes(at: index, effectiveRange: nil))
    }

    func apply(to attributes: inout [NSAttributedString.Key: Any]) {
        switch self {
        case .hb(let font): attributes[.ebookHBFont] = font
        }
    }

    func resized(_ size: CGFloat) -> Self {
        switch self {
        case .hb(let font): .hb(font.resized(size))
        }
    }

    var size: CGFloat {
        switch self {
        case .hb(let font): font.size
        }
    }

    var ascent: CGFloat {
        switch self {
        case .hb(let font): font.size * (font.metrics?.ascent ?? 0.8)
        }
    }

    var descent: CGFloat {
        switch self {
        case .hb(let font): font.size * (font.metrics?.descent ?? 0.2)
        }
    }

    var leading: CGFloat {
        switch self {
        case .hb(let font): font.size * (font.metrics?.leading ?? 0)
        }
    }

    var xHeight: CGFloat {
        switch self {
        case .hb(let font): font.size * (font.metrics?.xHeight ?? 0.5)
        }
    }
}
