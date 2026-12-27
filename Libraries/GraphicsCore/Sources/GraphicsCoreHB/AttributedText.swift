import Foundation
import GraphicsCore

/// Foundation attribute keys with GraphicsCore values. No native font handles are required.
public extension NSAttributedString.Key {
    static let hbStyle = Self("GraphicsCoreHB.style")                 // HBTextStyle
    static let hbFont = Self("GraphicsCoreHB.font")                   // FontRequest
    static let hbParagraph = Self("GraphicsCoreHB.paragraph")         // HBParagraphStyle
    static let hbTracking = Self("GraphicsCoreHB.tracking")           // Double
    static let hbBaselineOffset = Self("GraphicsCoreHB.baseline")     // Double
    static let hbForeground = Self("GraphicsCoreHB.foreground")       // ColorValue
    static let hbBackground = Self("GraphicsCoreHB.background")       // ColorValue
    static let hbUnderlineColor = Self("GraphicsCoreHB.underlineColor") // ColorValue
    static let hbUnderline = Self("GraphicsCoreHB.underline")         // Bool
    static let hbStrikethrough = Self("GraphicsCoreHB.strikethrough") // Bool
    static let hbLink = Self("GraphicsCoreHB.link")                   // String
    static let hbRuby = Self("GraphicsCoreHB.ruby")                   // HBRuby
    static let hbAttachment = Self("GraphicsCoreHB.attachment")       // HBAttachment
}

/// Snapshot the Foundation string into immutable ranges before sharing across tasks.
public struct HBAttributedText: Sendable {
    public let input: GraphicsCore.TextRange
    public let defaultStyle: HBTextStyle
    public let spans: [HBSpan]

    public init(_ text: NSAttributedString, defaultStyle: HBTextStyle) throws {
        let source = TextIndexMap(text.string)
        input = try source.range(0..<text.length, in: .utf16)
        self.defaultStyle = defaultStyle
        var result: [HBSpan] = []
        var cursor = 0
        while cursor < text.length {
            var effective = NSRange()
            let attributes = text.attributes(at: cursor, effectiveRange: &effective)
            func value<T>(_ key: NSAttributedString.Key, _: T.Type) throws -> T? {
                guard let raw = attributes[key] else { return nil }
                guard let typed = raw as? T else { throw FontError.invalidRun }
                return typed
            }
            var style = try value(.hbStyle, HBTextStyle.self) ?? defaultStyle
            if let font = try value(.hbFont, FontRequest.self) { style.font = font }
            if let settings = try value(.hbParagraph, HBParagraphStyle.self) { style.paragraph = settings }
            if let tracking = try value(.hbTracking, Double.self) { style.tracking = tracking }
            if let offset = try value(.hbBaselineOffset, Double.self) { style.baselineOffset = offset }
            if let color = try value(.hbForeground, ColorValue.self) { style.foreground = color }
            if let color = try value(.hbBackground, ColorValue.self) { style.background = color }
            if let color = try value(.hbUnderlineColor, ColorValue.self) { style.underlineColor = color }
            if let underline = try value(.hbUnderline, Bool.self) { style.underline = underline }
            if let strike = try value(.hbStrikethrough, Bool.self) { style.strikethrough = strike }
            if let link = try value(.hbLink, String.self) { style.link = link }
            if let object = try value(.hbAttachment, HBAttachment.self) { style.attachment = object }
            if let ruby = try value(.hbRuby, HBRuby.self) { style.ruby = ruby }
            let end = NSMaxRange(effective)
            guard end > cursor else { throw TextIndexError.invalidMapping }
            let range = try source.range(cursor..<end, in: .utf16)
            result.append(HBSpan(range: range, style: style))
            cursor = end
        }
        spans = result
    }

    public func framesetter(fonts: HBFonts, extent: Double,
                            paragraph: HBParagraphStyle = .init()) throws -> HBFramesetter {
        try HBFramesetter(fonts: fonts, input: input, defaultStyle: defaultStyle, spans: spans,
                                extent: extent, paragraph: paragraph)
    }
}
