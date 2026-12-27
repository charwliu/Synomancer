import Foundation

enum ParagraphDirection { case natural, leftToRight, rightToLeft }
enum ParagraphAlignment { case natural, left, right, center, justified }

enum TextAttribute {
    static var foregroundColor: CFString { "EBookForegroundColor" as CFString }
    static var verticalForms: CFString { "EBookVerticalForms" as CFString }
    static var underlineStyle: CFString { "EBookUnderlineStyle" as CFString }
    static var underlineColor: CFString { "EBookUnderlineColor" as CFString }
    static var kern: CFString { "EBookKern" as CFString }
    static var tracking: CFString { "EBookTracking" as CFString }
    static var language: CFString { "EBookLanguage" as CFString }
    static var writingDirection: CFString { "EBookWritingDirection" as CFString }
}
