#if os(macOS)
import AppKit

// Old PDFKit clients use methods where the modern base class exposes properties.
// Keep the model on PDFAnnotation, including geometry relative to its bounds.
extension PDFAnnotation {
    static func legacyClass(for kind: String) -> PDFAnnotation.Type {
        switch kind {
        case "Circle": PDFAnnotationCircle.self
        case "Square": PDFAnnotationSquare.self
        case "Line": PDFAnnotationLine.self
        case "Ink": PDFAnnotationInk.self
        case "Highlight", "Underline", "StrikeOut", "Squiggly", "Redact": PDFAnnotationMarkup.self
        case "Text": PDFAnnotationText.self
        case "FreeText": PDFAnnotationFreeText.self
        case "Link": PDFAnnotationLink.self
        case "Popup": PDFAnnotationPopup.self
        case "Stamp": PDFAnnotationStamp.self
        default: PDFAnnotation.self
        }
    }

    static var legacySubtype: PDFAnnotationSubtype? {
        switch self {
        case is PDFAnnotationCircle.Type: .circle
        case is PDFAnnotationSquare.Type: .square
        case is PDFAnnotationLine.Type: .line
        case is PDFAnnotationInk.Type: .ink
        case is PDFAnnotationMarkup.Type: .highlight
        case is PDFAnnotationText.Type: .text
        case is PDFAnnotationFreeText.Type: .freeText
        case is PDFAnnotationLink.Type: .link
        case is PDFAnnotationPopup.Type: .popup
        case is PDFAnnotationStamp.Type: .stamp
        default: nil
        }
    }
}

open class PDFAnnotationSquare: PDFAnnotation {
    open func interiorColor() -> NSColor! { super.interiorColor }
    open func setInteriorColor(_ color: NSColor!) { super.interiorColor = color }
}

open class PDFAnnotationCircle: PDFAnnotation {
    open func interiorColor() -> NSColor! { super.interiorColor }
    open func setInteriorColor(_ color: NSColor!) { super.interiorColor = color }
}

open class PDFAnnotationLine: PDFAnnotation {
    open func startPoint() -> NSPoint { super.startPoint }
    open func endPoint() -> NSPoint { super.endPoint }
    open func startLineStyle() -> PDFLineStyle { super.startLineStyle }
    open func endLineStyle() -> PDFLineStyle { super.endLineStyle }
    open func setStart(_ point: NSPoint) { super.startPoint = point }
    open func setEnd(_ point: NSPoint) { super.endPoint = point }
    open func setStart(_ style: PDFLineStyle) { super.startLineStyle = style }
    open func setEnd(_ style: PDFLineStyle) { super.endLineStyle = style }
    open func interiorColor() -> NSColor! { super.interiorColor }
    open func setInteriorColor(_ color: NSColor!) { super.interiorColor = color }
}

open class PDFAnnotationInk: PDFAnnotation {
    open func paths() -> [Any]! { super.paths }
    open override func add(_ path: NSBezierPath!) { if let path { super.add(path) } }
    open override func remove(_ path: NSBezierPath!) { if let path { super.remove(path) } }
}

open class PDFAnnotationMarkup: PDFAnnotation {
    open func markupType() -> PDFMarkupType { super.markupType }
    open func setMarkupType(_ type: PDFMarkupType) { super.markupType = type }
    open func quadrilateralPoints() -> [Any]! { super.quadrilateralPoints }
    open func setQuadrilateralPoints(_ points: [Any]!) {
        guard let points else { super.quadrilateralPoints = nil; return }
        if let values = points as? [NSValue] { super.quadrilateralPoints = values }
    }
}

open class PDFAnnotationText: PDFAnnotation {
    open func iconType() -> PDFTextAnnotationIconType { super.iconType }
    open func setIconType(_ type: PDFTextAnnotationIconType) { super.iconType = type }
}

open class PDFAnnotationFreeText: PDFAnnotation {
    open func alignment() -> NSTextAlignment { super.alignment }
    open func setAlignment(_ alignment: NSTextAlignment) { super.alignment = alignment }
    open func font() -> NSFont! { super.font }
    open func setFont(_ font: NSFont!) { super.font = font }
    open func fontColor() -> NSColor! { super.fontColor }
    open func setFontColor(_ color: NSColor!) { super.fontColor = color }
}

open class PDFAnnotationLink: PDFAnnotation {
    open func destination() -> PDFDestination! { super.destination }
    open func setDestination(_ destination: PDFDestination!) { super.destination = destination }
    open func url() -> URL! { super.url }
    open func setURL(_ url: URL!) { super.url = url }
}

open class PDFAnnotationPopup: PDFAnnotation {
    open func isOpen() -> Bool { super.isOpen }
    open func setIsOpen(_ isOpen: Bool) { super.isOpen = isOpen }
}

open class PDFAnnotationStamp: PDFAnnotation {
    open func name() -> String! { stampName ?? "" }
    open func setName(_ name: String!) { stampName = name }
}
#endif
