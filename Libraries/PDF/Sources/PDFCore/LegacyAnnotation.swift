#if os(macOS)
import AppKit

// Old PDFKit clients use methods where the modern base class exposes properties.
// Keep the model on PDFAnnotation, including geometry relative to its bounds.
extension PDFAnnotation {
    static func legacyClass(for kind: String, field: String?) -> PDFAnnotation.Type {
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
        case "Widget":
            switch field {
            case "Tx": PDFAnnotationTextWidget.self
            case "Ch": PDFAnnotationChoiceWidget.self
            case "Btn": PDFAnnotationButtonWidget.self
            default: PDFAnnotation.self
            }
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
        case is PDFAnnotationTextWidget.Type, is PDFAnnotationChoiceWidget.Type, is PDFAnnotationButtonWidget.Type: .widget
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

open class PDFAnnotationTextWidget: PDFAnnotation {
    open func fieldName() -> String! { super.fieldName }
    open func setFieldName(_ value: String!) { super.fieldName = value }
    open func font() -> NSFont! { super.font }
    open func setFont(_ value: NSFont!) { super.font = value }
    open func fontColor() -> NSColor! { super.fontColor }
    open func setFontColor(_ value: NSColor!) { super.fontColor = value }
    open func backgroundColor() -> NSColor! { super.backgroundColor }
    open func setBackgroundColor(_ value: NSColor!) { super.backgroundColor = value }
    open func alignment() -> NSTextAlignment { super.alignment }
    open func setAlignment(_ value: NSTextAlignment) { super.alignment = value }
    open func isMultiline() -> Bool { super.isMultiline }
    open func setIsMultiline(_ value: Bool) { super.isMultiline = value }
    open func maximumLength() -> Int { super.maximumLength }
    open func setMaximumLength(_ value: Int) { super.maximumLength = value }
    open func stringValue() -> String! { super.widgetStringValue }
    open func setStringValue(_ value: String!) { super.widgetStringValue = value }

    open func rotation() -> Int { widgetLook?.rotation ?? 0 }
    open func setRotation(_ rotation: Int32) {
        let look = widgetLook ?? PDFAppearanceCharacteristics()
        look.rotation = Int(rotation)
        widgetLook = look
    }

    open func attributedStringValue() -> NSAttributedString! {
        guard let text = widgetStringValue else { return nil }
        var attributes = [NSAttributedString.Key: Any]()
        attributes[.font] = super.font
        attributes[.foregroundColor] = super.fontColor
        return NSAttributedString(string: text, attributes: attributes)
    }

    open func setAttributedStringValue(_ value: NSAttributedString!) {
        widgetStringValue = value?.string
        guard let value, value.length > 0 else { return }
        let attributes = value.attributes(at: 0, effectiveRange: nil)
        if let font = attributes[.font] as? NSFont { super.font = font }
        if let color = attributes[.foregroundColor] as? NSColor { super.fontColor = color }
    }
}

open class PDFAnnotationChoiceWidget: PDFAnnotation {
    open func fieldName() -> String! { super.fieldName }
    open func setFieldName(_ value: String!) { super.fieldName = value }
    open func font() -> NSFont! { super.font }
    open func setFont(_ value: NSFont!) { super.font = value }
    open func fontColor() -> NSColor! { super.fontColor }
    open func setFontColor(_ value: NSColor!) { super.fontColor = value }
    open func backgroundColor() -> NSColor! { super.backgroundColor }
    open func setBackgroundColor(_ value: NSColor!) { super.backgroundColor = value }
    open func isListChoice() -> Bool { super.isListChoice }
    open func setIsListChoice(_ value: Bool) { super.isListChoice = value }
    open func stringValue() -> String! { super.widgetStringValue }
    open func setStringValue(_ value: String!) { super.widgetStringValue = value }

    open func choices() -> [Any]! { super.choices }
    open func setChoices(_ options: [Any]!) {
        guard let options else { super.choices = nil; super.values = nil; return }
        var labels = [String](), exports = [String]()
        for item in options {
            if let label = item as? String {
                labels.append(label)
                exports.append(label)
            } else if let pair = item as? [String], pair.count == 2 {
                labels.append(pair[1])
                exports.append(pair[0])
            } else { return }
        }
        super.choices = labels
        super.values = exports == labels ? nil : exports
    }
}

open class PDFAnnotationButtonWidget: PDFAnnotation {
    open func fieldName() -> String! { super.fieldName }
    open func setFieldName(_ value: String!) { super.fieldName = value }
    open func font() -> NSFont! { super.font }
    open func setFont(_ value: NSFont!) { super.font = value }
    open func fontColor() -> NSColor! { super.fontColor }
    open func setFontColor(_ value: NSColor!) { super.fontColor = value }
    open func backgroundColor() -> NSColor! { super.backgroundColor }
    open func setBackgroundColor(_ value: NSColor!) { super.backgroundColor = value }
    open func allowsToggleToOff() -> Bool { super.allowsToggleToOff }
    open func setAllowsToggleToOff(_ value: Bool) { super.allowsToggleToOff = value }
    open func caption() -> String! { super.caption }
    open func setCaption(_ value: String!) { super.caption = value }
    open func controlType() -> PDFWidgetControlType { super.widgetControlType }
    open func setControlType(_ value: PDFWidgetControlType) { super.widgetControlType = value }
    open func onStateValue() -> String! { super.buttonWidgetStateString }
    open func setOnStateValue(_ value: String!) { super.buttonWidgetStateString = value }

    open func state() -> Int { buttonWidgetState.rawValue }
    open func setState(_ value: Int) {
        if let state = PDFWidgetCellState(rawValue: value) { buttonWidgetState = state }
    }
}
#endif
