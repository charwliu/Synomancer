import PDFCore
import SwiftText
#if os(macOS)
import AppKit
#else
import UIKit
#endif

func pageStyles(_ page: PDFPage, raw: String) -> [TextStyleRun] {
    guard let value = page.attributedString, value.string.utf8.elementsEqual(raw.utf8) else { return [] }
    var styles: [TextStyleRun] = []
    value.enumerateAttributes(in: NSRange(location: 0, length: value.length)) { attributes, range, _ in
        #if os(macOS)
        let traits = (attributes[.font] as? NSFont)?.fontDescriptor.symbolicTraits
        let bold = traits?.contains(.bold) == true
        let italic = traits?.contains(.italic) == true
        #else
        let traits = (attributes[.font] as? UIFont)?.fontDescriptor.symbolicTraits
        let bold = traits?.contains(.traitBold) == true
        let italic = traits?.contains(.traitItalic) == true
        #endif
        let link = attributes[.link] as? URL
        guard bold || italic || link != nil,
              let span = Range(range, in: raw), span.lowerBound.samePosition(in: raw) != nil,
              span.upperBound.samePosition(in: raw) != nil else { return }
        styles.append(TextStyleRun(utf16: range.location..<NSMaxRange(range), bold: bold, italic: italic, link: link))
    }
    return styles
}
