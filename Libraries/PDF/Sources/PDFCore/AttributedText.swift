import CoreGraphics
import Foundation
#if os(macOS)
import AppKit
private typealias TextFont = NSFont
#else
import UIKit
private typealias TextFont = UIFont
#endif

struct ReadingFace: Hashable, Sendable {
    let postScriptName: String
    let bold, italic: Bool
    #if os(macOS)
    var lookupScope: SIMD2<UInt64>?
    #endif

    init(_ base: String?, descriptor: Dict?) {
        let raw = descriptor.flatMap { name($0, "FontName") } ?? base ?? ""
        let prefix = raw.utf8.prefix(6)
        let subset = prefix.count == 6 && prefix.allSatisfy { (65...90).contains($0) } && raw.dropFirst(6).first == "+"
        postScriptName = raw.utf8.count > 255 ? "" : String(raw.dropFirst(subset ? 7 : 0))
        let tag = postScriptName.lowercased()
        var weight: CGFloat = 0, angle: CGFloat = 0
        var flags: CGPDFInteger = 0
        if let descriptor {
            CGPDFDictionaryGetNumber(descriptor, "FontWeight", &weight)
            CGPDFDictionaryGetNumber(descriptor, "ItalicAngle", &angle)
            CGPDFDictionaryGetInteger(descriptor, "Flags", &flags)
        }
        bold = weight >= 700 || flags & (1 << 18) != 0 || tag.contains("bold")
        italic = angle != 0 || flags & 64 != 0 || tag.contains("italic") || tag.contains("oblique")
    }
}

struct ReadingStyle: Hashable, Sendable {
    let face: ReadingFace
    let size: CGFloat

    fileprivate var font: TextFont {
        let font = TextFont(name: face.postScriptName, size: size) ?? TextFont.systemFont(ofSize: size)
        var traits = font.fontDescriptor.symbolicTraits
        #if os(macOS)
        if face.bold { traits.insert(.bold) }
        if face.italic { traits.insert(.italic) }
        guard traits != font.fontDescriptor.symbolicTraits else { return font }
        return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: size) ?? font
        #else
        if face.bold { traits.insert(.traitBold) }
        if face.italic { traits.insert(.traitItalic) }
        guard traits != font.fontDescriptor.symbolicTraits,
              let descriptor = font.fontDescriptor.withSymbolicTraits(traits) else { return font }
        return UIFont(descriptor: descriptor, size: size)
        #endif
    }
}

struct ReadingStyleRun: Sendable {
    let style: ReadingStyle
    var range: NSRange
}

extension PDFPage {
    /// Ranges are in the extracted UTF-16 string. Resolve fonts only when
    /// attributed text is requested, never while rendering or indexing.
    public var attributedString: NSAttributedString? {
        guard let reading = try? readingPage() else { return nil }
        let result = NSMutableAttributedString(string: reading.text)
        var fonts = [ReadingStyle: TextFont]()
        for run in reading.styles {
            let font = fonts[run.style] ?? run.style.font
            if fonts.count < 1024 { fonts[run.style] = font }
            result.addAttribute(.font, value: font, range: run.range)
        }
        let links = annotations.compactMap { mark -> (CGRect, URL)? in
            guard let url = mark.url, PDFReadingLink.allowed(url) else { return nil }
            return (mark.bounds, url)
        }
        if !links.isEmpty {
            forEachCluster { range, box in
                let center = CGPoint(x: box.midX, y: box.midY)
                if let link = links.last(where: { $0.0.contains(center) }) {
                    result.addAttribute(.link, value: link.1, range: range)
                }
            }
        }
        return result
    }
}
