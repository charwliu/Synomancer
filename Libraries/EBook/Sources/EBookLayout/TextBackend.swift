import Foundation
#if !EBOOK_HB_ONLY
import CoreText
import GraphicsCoreCT

typealias NativeLine = CTLine
typealias NativeFrame = CTFrame
typealias NativeFramesetter = CTFramesetter
typealias NativeRun = CTRun
typealias NativeExtractor = any CoreTextGlyphExtractor
typealias ParagraphDirection = CTWritingDirection
typealias ParagraphAlignment = CTTextAlignment
#else
// Uninhabited payloads keep shared page and line storage free of platform objects.
typealias NativeLine = Never
typealias NativeFrame = Never
typealias NativeFramesetter = Never
typealias NativeRun = Never
typealias NativeExtractor = Never
enum ParagraphDirection { case natural, leftToRight, rightToLeft }
enum ParagraphAlignment { case natural, left, right, center, justified }
#endif

enum TextAttribute {
    #if EBOOK_HB_ONLY
    static var foregroundColor: CFString { "EBookForegroundColor" as CFString }
    static var verticalForms: CFString { "EBookVerticalForms" as CFString }
    static var underlineStyle: CFString { "EBookUnderlineStyle" as CFString }
    static var underlineColor: CFString { "EBookUnderlineColor" as CFString }
    static var kern: CFString { "EBookKern" as CFString }
    static var tracking: CFString { "EBookTracking" as CFString }
    static var language: CFString { "EBookLanguage" as CFString }
    static var paragraphStyle: CFString { "EBookParagraphStyle" as CFString }
    static var runDelegate: CFString { "EBookRunDelegate" as CFString }
    static var font: CFString { "EBookFont" as CFString }
    static var writingDirection: CFString { "EBookWritingDirection" as CFString }
    #else
    static var foregroundColor: CFString { kCTForegroundColorAttributeName }
    static var verticalForms: CFString { kCTVerticalFormsAttributeName }
    static var underlineStyle: CFString { kCTUnderlineStyleAttributeName }
    static var underlineColor: CFString { kCTUnderlineColorAttributeName }
    static var kern: CFString { kCTKernAttributeName }
    static var tracking: CFString { kCTTrackingAttributeName }
    static var language: CFString { kCTLanguageAttributeName }
    static var paragraphStyle: CFString { kCTParagraphStyleAttributeName }
    static var runDelegate: CFString { kCTRunDelegateAttributeName }
    static var font: CFString { kCTFontAttributeName }
    static var writingDirection: CFString { kCTWritingDirectionAttributeName }
    #endif
}
