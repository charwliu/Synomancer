import CoreGraphics
import Foundation
@_spi(Rendering) import GraphicsCore
#if os(macOS)
import AppKit
public typealias PDFAnnotationFont = NSFont
public typealias PDFAnnotationPath = NSBezierPath
public typealias PDFAnnotationColor = NSColor
#else
import UIKit
public typealias PDFAnnotationFont = UIFont
public typealias PDFAnnotationPath = UIBezierPath
public typealias PDFAnnotationColor = UIColor
#endif

public struct PDFAnnotationSubtype: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let widget = Self(rawValue: "/Widget")
    public static let popup = Self(rawValue: "/Popup")
    public static let stamp = Self(rawValue: "/Stamp")
    public static let ink = Self(rawValue: "/Ink")
    public static let link = Self(rawValue: "/Link")
    public static let text = Self(rawValue: "/Text")
    public static let freeText = Self(rawValue: "/FreeText")
    public static let highlight = Self(rawValue: "/Highlight")
    public static let underline = Self(rawValue: "/Underline")
    public static let strikeOut = Self(rawValue: "/StrikeOut")
    /// A pending redaction outline. Saving this mark leaves the underlying content intact.
    public static let redact = Self(rawValue: "/Redact")
    public static let squiggly = Self(rawValue: "/Squiggly")
    public static let line = Self(rawValue: "/Line")
    public static let square = Self(rawValue: "/Square")
    public static let circle = Self(rawValue: "/Circle")
    public static let polygon = Self(rawValue: "/Polygon")
    public static let polyLine = Self(rawValue: "/PolyLine")
}

public struct PDFAnnotationLineEndingStyle: RawRepresentable, Hashable, Sendable, _ObjectiveCBridgeable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let none = Self(rawValue: "/None")
    public static let square = Self(rawValue: "/Square")
    public static let circle = Self(rawValue: "/Circle")
    public static let diamond = Self(rawValue: "/Diamond")
    public static let openArrow = Self(rawValue: "/OpenArrow")
    public static let closedArrow = Self(rawValue: "/ClosedArrow")

    // SDK typed names cross the annotation dictionary as NSString values.
    public func _bridgeToObjectiveC() -> NSString { rawValue as NSString }
    public static func _forceBridgeFromObjectiveC(_ value: NSString, result: inout Self?) {
        result = Self(rawValue: value as String)
    }
    public static func _conditionallyBridgeFromObjectiveC(_ value: NSString, result: inout Self?) -> Bool {
        _forceBridgeFromObjectiveC(value, result: &result)
        return true
    }
    public static func _unconditionallyBridgeFromObjectiveC(_ value: NSString?) -> Self {
        Self(rawValue: value as String? ?? "")
    }
}

public struct PDFAnnotationHighlightingMode: RawRepresentable, Hashable, Sendable, _ObjectiveCBridgeable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let none = Self(rawValue: "/N")
    public static let invert = Self(rawValue: "/I")
    public static let outline = Self(rawValue: "/O")
    public static let push = Self(rawValue: "/P")
    static let tokens: Set<String> = [none.rawValue, invert.rawValue, outline.rawValue, push.rawValue]

    // SDK typed names cross the annotation dictionary as NSString values.
    public func _bridgeToObjectiveC() -> NSString { rawValue as NSString }
    public static func _forceBridgeFromObjectiveC(_ value: NSString, result: inout Self?) {
        result = Self(rawValue: value as String)
    }
    public static func _conditionallyBridgeFromObjectiveC(_ value: NSString, result: inout Self?) -> Bool {
        _forceBridgeFromObjectiveC(value, result: &result)
        return true
    }
    public static func _unconditionallyBridgeFromObjectiveC(_ value: NSString?) -> Self {
        Self(rawValue: value as String? ?? "")
    }
}

public enum PDFLineStyle: Int, Sendable {
    case none, square, circle, diamond, openArrow, closedArrow

    private static let names = ["/None", "/Square", "/Circle", "/Diamond", "/OpenArrow", "/ClosedArrow"]
    var token: String { Self.names[rawValue] }
    init?(token: String) {
        guard let value = Self.names.firstIndex(of: token) else { return nil }
        self.init(rawValue: value)
    }

    static func read(_ item: ResourceDict) throws -> (PDFLineStyle, PDFLineStyle) {
        guard has(item, "LE") else { return (.none, .none) }
        let ends = try require(list(item, "LE"))
        guard resourceCount(ends) == 2 else { throw PDFUnsupported("line endings") }
        func style(_ index: Int) throws -> PDFLineStyle {
            var raw: String?
            guard resourceName(ends, index, &raw), let raw,
                  let style = PDFLineStyle(token: "/" + raw) else {
                throw PDFUnsupported("line end style")
            }
            return style
        }
        return try (style(0), style(1))
    }
}

public struct PDFAnnotationWidgetSubtype: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let text = Self(rawValue: "/Tx")
    public static let button = Self(rawValue: "/Btn")
    public static let choice = Self(rawValue: "/Ch")
    public static let signature = Self(rawValue: "/Sig")
}

public enum PDFWidgetControlType: Int, Sendable {
    case unknownControl = -1, pushButtonControl, radioButtonControl, checkBoxControl
}

public enum PDFWidgetCellState: Int, Sendable {
    case mixedState = -1, offState, onState
}

public struct PDFAnnotationKey: RawRepresentable, Hashable, Sendable, _HasCustomAnyHashableRepresentation {
    public func _toCustomAnyHashable() -> AnyHashable? { AnyHashable(rawValue) }
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let appearanceDictionary = Self(rawValue: "/AP")
    public static let appearanceState = Self(rawValue: "/AS")
    public static let border = Self(rawValue: "/Border")
    public static let color = Self(rawValue: "/C")
    public static let name = Self(rawValue: "/NM")
    public static let page = Self(rawValue: "/P")
    public static let rect = Self(rawValue: "/Rect")
    public static let subtype = Self(rawValue: "/Subtype")
    public static let action = Self(rawValue: "/A")
    public static let additionalActions = Self(rawValue: "/AA")
    public static let borderStyle = Self(rawValue: "/BS")
    public static let defaultAppearance = Self(rawValue: "/DA")
    public static let destination = Self(rawValue: "/Dest")
    public static let highlightingMode = Self(rawValue: "/H")
    public static let inklist = Self(rawValue: "/InkList")
    public static let interiorColor = Self(rawValue: "/IC")
    public static let linePoints = Self(rawValue: "/L")
    public static let lineEndingStyles = Self(rawValue: "/LE")
    public static let open = Self(rawValue: "/Open")
    public static let parent = Self(rawValue: "/Parent")
    public static let popup = Self(rawValue: "/Popup")
    public static let quadding = Self(rawValue: "/Q")
    public static let quadPoints = Self(rawValue: "/QuadPoints")
    public static let widgetDownCaption = Self(rawValue: "/AC")
    public static let widgetBorderColor = Self(rawValue: "/BC")
    public static let widgetBackgroundColor = Self(rawValue: "/BG")
    public static let widgetCaption = Self(rawValue: "/CA")
    public static let widgetDefaultValue = Self(rawValue: "/DV")
    public static let widgetFieldFlags = Self(rawValue: "/Ff")
    public static let widgetFieldType = Self(rawValue: "/FT")
    public static let widgetAppearanceDictionary = Self(rawValue: "/MK")
    public static let widgetMaxLen = Self(rawValue: "/MaxLen")
    public static let widgetOptions = Self(rawValue: "/Opt")
    public static let widgetRotation = Self(rawValue: "/R")
    public static let widgetRolloverCaption = Self(rawValue: "/RC")
    public static let widgetTextLabelUI = Self(rawValue: "/TU")
    public static let widgetValue = Self(rawValue: "/V")
    public static let contents = Self(rawValue: "/Contents")
    public static let iconName = Self(rawValue: "/Name")
    public static let flags = Self(rawValue: "/F")
    public static let textLabel = Self(rawValue: "/T")
    public static let date = Self(rawValue: "/M")
}

public enum PDFMarkupType: Int, Sendable {
    case highlight, strikeOut, underline, redact
}

public struct PDFShapeStyle: Sendable, Equatable {
    public enum BorderEffect: Sendable, Equatable { case solid, cloudy(intensity: Double) }
    public var borderEffect: BorderEffect
    public var cornerRadius: Double
    public var fillOpacity: Double
    public var hatch: PDFAnnotationHatch
    public var strokeHidden: Bool

    public init(borderEffect: BorderEffect = .solid, cornerRadius: Double = 0, fillOpacity: Double = 1,
                hatch: PDFAnnotationHatch = .init(), strokeHidden: Bool = false) {
        self.borderEffect = borderEffect
        self.cornerRadius = cornerRadius
        self.fillOpacity = fillOpacity
        self.hatch = hatch
        self.strokeHidden = strokeHidden
    }
}

public struct PDFNoteStyle: Sendable, Equatable {
    public enum Weight: Int, Sendable { case regular, medium, bold, italic }
    public var size: Double
    public var weight: Weight

    public init(size: Double, weight: Weight = .regular) {
        self.size = size
        self.weight = weight
    }
}

/// Callout geometry in unrotated PDF user space, ordered from the arrow to the text.
public struct PDFCallout: Sendable, Equatable {
    public var textBounds: Rect2D
    public var tip: Point2D
    public var knee: Point2D?
    public var anchor: Point2D
    public var ending: PDFLineStyle

    public init(textBounds: Rect2D, tip: Point2D, knee: Point2D? = nil, anchor: Point2D,
                ending: PDFLineStyle = .openArrow) {
        self.textBounds = textBounds
        self.tip = tip
        self.knee = knee
        self.anchor = anchor
        self.ending = ending
    }

    fileprivate var points: [Point2D] { [tip, knee, anchor].compactMap { $0 } }
    fileprivate var styleEnding: PDFTextBoxStyle.Ending {
        ending == .openArrow ? .open : ending == .closedArrow ? .closed : .none
    }
}

/// Keep PDFCore additions separate from the overridable PDFKit surface.
/// Older subclasses can have their own stored properties with these names.
public protocol PDFAnnotationStyling: AnyObject {}

extension PDFAnnotationStyling where Self: PDFAnnotation {
    public var stamp: PDFStamp? {
        get { nativeStamp }
        set { nativeStamp = newValue }
    }
    public var callout: PDFCallout? {
        get { nativeCallout }
        set { nativeCallout = newValue }
    }
    /// Nil preserves imported artwork. Automatic requests regeneration.
    public var appearance: PDFAnnotationAppearance? {
        get { nativeAppearance }
        set { nativeAppearance = newValue }
    }
    public var rotation: Int {
        get { nativeRotation }
        set { nativeRotation = newValue }
    }
}

open class PDFAnnotation: NSObject, NSCopying, NSSecureCoding, PDFAnnotationStyling {
    /// The caller supplies a display-box context. Apply the page transform
    /// once inside an override, just as for standalone annotation drawing.
    open func draw(with box: PDFDisplayBox, in context: CGContext) {
        #if os(macOS)
        if Swift.type(of: self) != PDFAnnotation.self {
            return PDFPageDrawing.withCurrentContext(context) { draw(with: box) }
        }
        #endif
        drawNative(with: box, in: context)
    }

    #if os(macOS)
    open func draw(with box: PDFDisplayBox) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        drawNative(with: box, in: context)
    }
    #endif

    // A foreground overlay can request its appearance while NoView keeps
    // the same mark out of the page pass. Hidden and Invisible still apply.
    var canDrawAppearance: Bool { layerVisible && annotationFlags & 3 == 0 && type != "Popup" }
    var visibleForDrawing: Bool { canDrawAppearance && shouldDisplay }

    // Assigning the public back-reference alone does not edit either page's /Annots.
    public weak var page: PDFPage?
    fileprivate(set) weak var attachedPage: PDFPage? {
        didSet { page = attachedPage }
    }
    private var subtypeName: String?
    public var type: String? {
        get { subtypeName }
        set {
            guard newValue != subtypeName else { return }
            let hadStroke = isShape || subtypeName == "Ink"
            let wasMarkup = markupStyle != nil
            subtypeName = newValue
            if wasMarkup, newValue != "Squiggly" { underlineStyle = nil }
            guard original == nil else { return }
            if hadStroke, !isShape, newValue != "Ink", newValue != "FreeText", newValue != "Link" {
                border = nil
            }
            if !wasMarkup || markupStyle == nil { configureSubtype(properties: nil) }
        }
    }
    fileprivate var originalMarkup: PDFMarkupStyle?
    public var markupStyle: PDFMarkupStyle? {
        get { type.flatMap(PDFMarkupStyle.init(rawValue:)) }
        set {
            guard markupStyle != nil || originalMarkup != nil, let newValue else { return }
            type = newValue.rawValue
            if newValue != .squiggly { underlineStyle = nil }
        }
    }
    public var markupType: PDFMarkupType {
        get {
            switch type {
            case "StrikeOut": .strikeOut
            case "Underline": .underline
            case "Redact": .redact
            default: .highlight
            }
        }
        set {
            guard markupStyle != nil || originalMarkup != nil else { return }
            switch newValue {
            case .highlight: markupStyle = .highlight
            case .strikeOut: markupStyle = .strikeOut
            case .underline: markupStyle = .underline
            case .redact: markupStyle = .redact
            }
        }
    }
    public var contents: String?
    /// Presentation state only. Not part of a PDF revision or its annotation flags.
    public var isHighlighted = false
    private(set) var highlightingMode: String?
    private var originalHighlightingMode: String?
    fileprivate weak var popupOwner: PDFAnnotation?
    fileprivate var panel: PDFAnnotation?
    fileprivate var originalPanel: PDFAnnotation?
    fileprivate var originalOpen = false
    public var isOpen = false
    public var popup: PDFAnnotation? {
        get { panel }
        set {
            guard panel !== newValue, let type, PDFReadingAnnotation.editableKinds.contains(type) else { return }
            if let next = newValue {
                guard next.type == "Popup", next.popupOwner == nil, next.attachedPage == nil else { return }
            }
            if let old = panel {
                attachedPage?.marks?.removeAll { $0 === old }
                old.attachedPage = nil
                old.popupOwner = nil
            }
            panel = newValue
            if let next = newValue {
                next.popupOwner = self
                next.attachedPage = attachedPage
                attachedPage?.marks?.append(next)
            }
        }
    }

    fileprivate func popupChange() throws -> PopupChange? {
        guard let panel else { return originalPanel == nil ? nil : .remove }
        if original != nil, panel === originalPanel, panel.bounds == panel.original?.bounds,
           panel.isOpen == panel.originalOpen { return nil }
        return .write(try PopupWindow(bounds: Rect2D(panel.bounds), open: panel.isOpen))
    }

    private var vectorDesign: PDFVectorStamp?
    private var typedFont: String?
    private var storedImage: PDFStampImage?
    fileprivate var imageSource: StampImageSource?
    fileprivate var stampDirty = false
    private var incompatibleStamp = false
    fileprivate var opaqueStamp = false
    fileprivate var stampOrigin: (bounds: CGRect, color: PDFAnnotationColor)?
    fileprivate var sourceRotation = 0
    fileprivate var stampState: String?
    fileprivate var originalStampState: String?

    private func imageDesign() throws -> PDFStampImage? {
        if let storedImage { return storedImage }
        return try imageSource?.image()
    }

    private func resetStamp() {
        legacyKeys.removeAll()
        vectorDesign = nil
        storedImage = nil
        imageSource = nil
        typedFont = nil
        stampDirty = true
        opaqueStamp = false
        stampOrigin = nil
        stampState = nil
        originalStampState = nil
        isHandwrittenSignature = false
        namedStamp = false
        stampName = nil
        incompatibleStamp = false
    }

    fileprivate var nativeStamp: PDFStamp? {
        get {
            guard type == "Stamp", !isHandwrittenSignature, !opaqueStamp else { return nil }
            if let vectorDesign, let components = try? colorComponents(),
               let value = try? PDFVectorStamp(name: vectorDesign.name, label: vectorDesign.label, detail: vectorDesign.detail,
                   rotation: rotation, color: .init(red: components[0], green: components[1], blue: components[2])) {
                return .vector(value)
            }
            if storedImage != nil || imageSource != nil { return (try? imageDesign()).map(PDFStamp.image) }
            return stampName.map(PDFStamp.named)
        }
        set {
            guard newValue != stamp else { return }
            resetStamp()
            incompatibleStamp = type != "Stamp"
            switch newValue {
            case .named(let name):
                stampName = name
                namedStamp = true
            case .vector(let value):
                vectorDesign = value
                stampName = "/" + value.name
                rotation = value.rotation
                color = Self.platformColor(.init(value.color))
                isHandwrittenSignature = value.name == "Signature"
            case .image(let image):
                storedImage = image
                stampName = "/Custom"
            case nil: break
            }
        }
    }

    public var signature: PDFSignatureAppearance? {
        get {
            guard isHandwrittenSignature else { return nil }
            if type == "Ink" { return (try? inkStrokes()).map(PDFSignatureAppearance.handwritten) }
            if let vectorDesign { return .typed(vectorDesign.label, fontName: typedFont ?? "") }
            return (try? imageDesign()).map(PDFSignatureAppearance.image)
        }
        set {
            guard newValue != signature else { return }
            resetStamp()
            guard let newValue else { return }
            isHandwrittenSignature = true
            switch newValue {
            case .handwritten(let strokes):
                guard type == "Ink", (1...2048).contains(strokes.count) else { incompatibleStamp = true; return }
                var left = 65536
                var result = [PDFAnnotationPath]()
                for points in strokes {
                    guard points.count >= 2, points.count <= left, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite })
                    else { incompatibleStamp = true; return }
                    left -= points.count
                    let path = CGMutablePath()
                    for (index, point) in points.enumerated() {
                        let p = CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
                        if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
                    }
                    result.append(PDFAnnotationPath(cgPath: path))
                }
                paths = result
            case .typed(let label, let font):
                stampName = "/Signature"
                typedFont = font
                vectorDesign = try? PDFVectorStamp(name: "Signature", label: label, color: .init(red: 0, green: 0, blue: 0))
                incompatibleStamp = type != "Stamp" || vectorDesign == nil || font.utf8.count > 128
            case .image(let image):
                stampName = "/Signature"
                storedImage = image
                incompatibleStamp = type != "Stamp"
            }
        }
    }

    fileprivate func loadStamp(_ item: ResourceDict, on page: PDFPage, at index: Int) {
        let angle = (try? integer(item, "SynomancerDesignRotation")) ?? 0
        guard [0, 90, 180, 270].contains(angle) else { opaqueStamp = true; return }
        rotation = angle
        sourceRotation = angle
        stampDirty = false
        if namedStamp { return }
        opaqueStamp = true
        switch PDFCore.name(item, "SynomancerStampSource") {
        case "Vector":
            guard let design = PDFCore.name(item, "Name"), let label = PDFCore.string(item, "SynomancerStampLabel"),
                  let ink = try? PDFInkColor.read(item, key: "C"),
                  let value = try? PDFVectorStamp(name: design, label: label, detail: PDFCore.string(item, "SynomancerStampDetail"),
                                                  rotation: angle, color: ink) else { return }
            vectorDesign = value
            typedFont = PDFCore.string(item, "SynomancerSignatureFont")
        case "Image":
            imageSource = StampImageSource(reader: page.reader, page: page.index + 1, index: index)
        default: return
        }
        supportsRedraw = true
        opaqueStamp = false
    }

    public var stampName: String?
    fileprivate var originalStampName: String?
    fileprivate var namedStamp = false

    /// PDFKit returns a leading slash on reopened stamps. Escape the name
    /// independently of the visible label and the annotation comment.
    private func stampDesign() throws -> (token: String, label: String) {
        let raw = stampName ?? "Draft"
        let label = raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
        guard (1...127).contains(label.utf8.count),
              !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw PDFUnsupported("stamp name") }
        var token = "/"
        for byte in label.utf8 {
            if (33...126).contains(byte), !"()<>[]{}/%#".utf8.contains(byte) {
                token.unicodeScalars.append(UnicodeScalar(byte))
            } else {
                token += String(format: "#%02X", byte)
            }
        }
        return (token, label)
    }

    public var iconType: PDFTextAnnotationIconType = .note
    fileprivate var originalIcon: PDFTextAnnotationIconType = .note
    public var modificationDate: Date?
    // /T is the field name on widgets, not the name of the reviewer.
    public var userName: String? {
        get { author }
        set { if type != "Widget" && type != "Link" { author = newValue } }
    }
    private(set) var annotationFlags = 4
    private var originalFlags = 0
    fileprivate var layerVisible = true
    public var shouldDisplay: Bool {
        get { annotationFlags & 32 == 0 }
        set { annotationFlags = newValue ? annotationFlags & ~32 : annotationFlags | 32 }
    }
    public var shouldPrint: Bool {
        get { annotationFlags & 4 != 0 }
        set { annotationFlags = newValue ? annotationFlags | 4 : annotationFlags & ~4 }
    }

    private var author: String?
    private var originalAuthor: String?
    private var originalDate: Date?

    fileprivate func loadMetadata(_ item: FieldNode) throws {
        originalFlags = try item.contains("F") ? item.unsigned("F") : 0
        annotationFlags = originalFlags
        if type == "Widget" || type == "Link", let mode = item.token("H") {
            highlightingMode = "/" + mode
            originalHighlightingMode = highlightingMode
        }
        annotationName = item.text("NM")
        originalName = annotationName
        if type == "Stamp" || type == "Ink" {
            for key in ["SynoSignType", "SignType", "ReaddleSignType", "SynomancerSignature"] {
                if let value = try? item.unsigned(key) { legacyKeys[key] = String(value) }
            }
            legacyKeys["ReaddleStampText"] = item.text("ReaddleStampText")
            originalKeys = legacyKeys
        }
        userName = item.text("T")
        modificationDate = item.node.date("M")
        originalAuthor = userName
        originalDate = modificationDate
    }

    func checkedDate() throws -> Date? {
        if let date = modificationDate, !(-62135596800.0..<253402300800.0).contains(date.timeIntervalSince1970) {
            throw PDFUnsupported("annotation date")
        }
        return modificationDate
    }

    fileprivate func metadataChanges() throws -> AnnotationMetadata {
        var change = AnnotationMetadata()
        if original != nil, discardStreams {
            change.removing.formUnion(["AP", "AS", "SynomancerAppearance", "SynomancerBaseAppearance"])
        } else if original != nil, stampState != originalStampState {
            guard let selector = importedAppearance?.selector else { throw PDFUnsupported("missing stamp state") }
            change.stampState = selector
        }
        if type == "Widget", original != nil, widgetLook != nil || originalLook != nil || textDirty || editedComb != nil {
            guard !invalidLook else { throw PDFUnsupported("malformed widget appearance") }
            var look = try WidgetAppearance(widgetLook, on: self)
            let changed = look != originalLook && (widgetLook != nil || originalLook != nil)
            if textDirty {
                guard let originalWidgetText else { throw PDFUnsupported("unsupported widget text style") }
                let style = try widgetTextStyle()
                if style != originalWidgetText { look.text = style }
            }
            look.updateCharacteristics = changed
            look.comb = editedComb
            if changed || look.text != nil || editedComb != nil { change.widgetAppearance = look }
        }
        if original != nil {
            change.popup = try popupChange()
            if type == "Text", isOpen != originalOpen || change.popup != nil {
                change.fields["Open"] = Data(String(change.popup == nil ? isOpen : panel?.isOpen ?? false).utf8)
            }
        }
        if type == "Stamp", original != nil, stampName != originalStampName {
            if stampName == nil { change.removing.insert("Name") }
            else { change.fields["Name"] = try Data(stampDesign().token.utf8) }
        }
        if original?.contents != nil, contents == nil, type != "FreeText", type != "Widget", type != "Link" {
            change.removing.insert("Contents")
        }
        if highlightingMode != originalHighlightingMode || (original == nil && highlightingMode != nil) {
            if let highlightingMode {
                guard PDFAnnotationHighlightingMode.tokens.contains(highlightingMode) else { throw PDFUnsupported("link highlighting") }
                change.fields["H"] = Data(highlightingMode.utf8)
            }
            else { change.removing.insert("H") }
        }
        if type == "FreeText", defaultStyle != originalDefaultStyle {
            if let defaultStyle { change.fields["DS"] = try Data(stringToken(defaultStyle).utf8) }
            else { change.removing.insert("DS") }
        }
        if annotationName != originalName {
            if let annotationName { change.fields["NM"] = try Data(stringToken(annotationName).utf8) }
            else { change.removing.insert("NM") }
        }
        for key in Set(legacyKeys.keys).union(originalKeys.keys) where legacyKeys[key] != originalKeys[key] {
            if let value = legacyKeys[key] {
                change.fields[key] = try Data((key == "ReaddleStampText" ? stringToken(value) : value).utf8)
            } else { change.removing.insert(key) }
        }
        if original == nil || annotationFlags != originalFlags {
            change.restoresDisplay = originalFlags & 32 != 0 && shouldDisplay
            change.fields["F"] = Data(String(annotationFlags).utf8)
        }
        if originalAuthor != userName {
            if let userName {
                guard userName.utf8.count <= 1024 else { throw PDFUnsupported("annotation author") }
                change.fields["T"] = try Data(stringToken(userName).utf8)
            } else { change.removing.insert("T") }
        }
        if originalDate != modificationDate {
            if let date = try checkedDate() {
                change.fields["M"] = Data("(\(snapshotDate(date)))".utf8)
            } else { change.removing.insert("M") }
        }
        if original != nil, noteStyle != originalNoteStyle {
            if let noteStyle {
                try validateNote()
                change.fields["SynomancerNoteSize"] = Data(String(Int(noteStyle.size)).utf8)
                change.fields["SynomancerNoteStyle"] = Data(String(noteStyle.weight.rawValue).utf8)
            } else {
                change.removing.formUnion(["SynomancerNoteSize", "SynomancerNoteStyle"])
            }
        }
        return change
    }

    private var frame: CGRect
    private var leader: PDFCallout?
    private var baseTextStyle: PDFTextBoxStyle?
    fileprivate var textDirty = false
    fileprivate var explicitOpacity: Double?
    fileprivate var nativeAppearance: PDFAnnotationAppearance?
    /// Whether the source has a normal appearance for the current state.
    public fileprivate(set) var hasAppearanceStream = false
    var sourceSlot: Int? { original?.index }
    public fileprivate(set) var importedAppearance: PDFImportedAppearance?
    fileprivate var originalAppearance: PDFAnnotationAppearance?
    fileprivate var forceAppearance = false
    fileprivate var hasSourceAppearanceDictionary = false
    private var discardStreams = false
    public fileprivate(set) var isHandwrittenSignature = false
    public var noteStyle: PDFNoteStyle?
    fileprivate var originalNoteStyle: PDFNoteStyle?
    private var requestedFont: String?
    public var opacity: Double {
        get { explicitOpacity ?? originalOpacity ?? 1 }
        set { explicitOpacity = newValue == (originalOpacity ?? 1) ? nil : newValue }
    }
    fileprivate var nativeRotation = 0 {
        didSet {
            guard oldValue != rotation else { return }
            if type == "Stamp" { stampDirty = true }
            if type == "FreeText" { textDirty = true }
        }
    }
    public var font: PDFAnnotationFont? {
        didSet {
            if oldValue != font {
                defaultAppearance = nil
                textDirty = true
                requestedFont = font?.fontName ?? ""
            }
        }
    }
    public var fontColor: PDFAnnotationColor? { didSet { if oldValue != fontColor { defaultAppearance = nil; textDirty = true } } }
    public var alignment: NSTextAlignment = .left { didSet { if oldValue != alignment { textDirty = true } } }

    public var bounds: CGRect {
        get {
            if leader != nil, !textDirty, !changedBorder, let original { return original.bounds }
            guard let leader else { return frame }
            // An explicit imported appearance uses the supplied annotation rectangle.
            if original == nil, case .imported? = nativeAppearance { return frame }
            let outer = StyledText.calloutGeometry(leader.textBounds, points: leader.points,
                width: Double(border?.lineWidth ?? 1.5), ending: leader.styleEnding).0
            return (try? PDFGeometry.rect(outer)) ?? .null
        }
        set {
            let before = bounds
            guard newValue != before else { return }
            frame = newValue
            guard leader != nil || vertices != nil, !before.isEmpty, !newValue.isEmpty else { return }
            guard let old = try? PDFGeometry.rect(before), let new = try? PDFGeometry.rect(newValue) else { return }
            let sx = new.size.width / old.size.width, sy = new.size.height / old.size.height
            func moved(_ point: Point2D) -> Point2D {
                Point2D(x: new.origin.x + (point.x - old.origin.x) * sx, y: new.origin.y + (point.y - old.origin.y) * sy)
            }
            if let vertices { self.vertices = vertices.map(moved) }
            guard var value = leader else { return }
            let box = value.textBounds
            value.textBounds = Rect2D(origin: moved(box.origin),
                size: Size2D(width: box.size.width * sx, height: box.size.height * sy))
            value.tip = moved(value.tip)
            value.knee = value.knee.map(moved)
            value.anchor = moved(value.anchor)
            leader = value
            textDirty = true
        }
    }

    fileprivate var nativeCallout: PDFCallout? {
        get { leader }
        set {
            guard newValue != leader else { return }
            if let previous = leader { frame = (try? PDFGeometry.rect(previous.textBounds)) ?? .null }
            leader = newValue
            textDirty = true
        }
    }

    public var textBoxStyle: PDFTextBoxStyle? {
        get {
            guard type == "FreeText", baseTextStyle != nil || textDirty else { return nil }
            return try? resolvedTextStyle()
        }
        set {
            guard newValue != textBoxStyle else { return }
            textDirty = true
            let box = leader.flatMap { try? PDFGeometry.rect($0.textBounds) } ?? frame
            baseTextStyle = newValue
            leader = nil
            frame = box
            rotation = newValue?.rotation ?? 0
            font = newValue.flatMap { PDFAnnotationFont(name: $0.font, size: $0.size) }
            requestedFont = newValue?.font
            fontColor = newValue.map { Self.platformColor($0.ink) }
            alignment = newValue?.alignment == 1 ? .center : newValue?.alignment == 2 ? .right : .left
            border = nil
            guard let style = newValue else { return }
            color = Self.platformColor(style.paper)
            if let tip = style.points.first, let anchor = style.points.last, let box = try? PDFGeometry.rect(box) {
                leader = PDFCallout(textBounds: box, tip: tip, knee: style.points.count == 3 ? style.points[1] : nil,
                    anchor: anchor, ending: style.ending == .open ? .openArrow : style.ending == .closed ? .closedArrow : .none)
                let edge = PDFBorder()
                edge.lineWidth = style.width
                if !style.dash.isEmpty { edge.dashPattern = style.dash }
                border = edge
            }
        }
    }

    private static func platformColor(_ ink: PDFTextBoxStyle.Ink) -> PDFAnnotationColor {
        PDFAnnotationColor(red: ink.color.r, green: ink.color.g, blue: ink.color.b, alpha: ink.alpha)
    }

    private func resolvedTextStyle() throws -> PDFTextBoxStyle {
        func ink(_ value: PDFAnnotationColor) throws -> PDFTextBoxStyle.Ink {
            let c = try colorComponents(value)
            return .init(.init(red: c[0], green: c[1], blue: c[2]), alpha: c[3])
        }
        let base = baseTextStyle
        if let leader {
            guard [.openArrow, .closedArrow, .none].contains(leader.ending), leader.textBounds.size.width > 0,
                  leader.textBounds.size.height > 0, leader.textBounds.origin.x.isFinite, leader.textBounds.origin.y.isFinite, leader.tip != (leader.knee ?? leader.anchor)
            else { throw PDFUnsupported("callout geometry") }
        }
        let edge = try border?.validated(allowZero: true)
        let foreground = try ink(fontColor ?? .black)
        guard [.left, .center, .right, .natural].contains(alignment) else { throw PDFUnsupported("text alignment") }
        return try PDFTextBoxStyle(font: requestedFont ?? "", size: font.map { Double($0.pointSize) } ?? base?.size ?? 12,
            rotation: rotation, ink: foreground, paper: ink(color), points: leader?.points ?? [],
            ending: leader?.styleEnding ?? .none, border: base?.border ?? foreground,
            width: edge?.width ?? 1.5, dash: edge?.dash ?? [], autoFit: base?.autoFit ?? false,
            alignment: alignment == .center ? 1 : alignment == .right ? 2 : 0)
    }
    /// Top left, top right, bottom left, bottom right in annotation-local coordinates.
    public var underlineStyle: PDFUnderlineStyle?
    fileprivate var originalUnderline: PDFUnderlineStyle?
    public var quadrilateralPoints: [NSValue]? {
        didSet { localQuads = nil }
    }
    private var localQuads: [PDFMarkupQuad]?
    fileprivate var linkQuadRegions: [PDFMarkupQuad]?

    fileprivate func hit(_ point: CGPoint) -> Bool {
        let frame = bounds
        guard visibleForDrawing, frame.contains(point) else { return false }
        if type == "Link", let linkQuadRegions {
            let location = Point2D(x: (point.x - frame.minX) / frame.width,
                                   y: (point.y - frame.minY) / frame.height)
            return linkQuadRegions.contains { $0.contains(location) }
        }
        guard markupStyle != nil, quadrilateralPoints != nil else { return true }
        if localQuads == nil {
            guard let points = try? markupPoints(relative: true).map(PDFGeometry.point) else { return false }
            localQuads = stride(from: 0, to: points.count, by: 4).compactMap { i in
                PDFMarkupQuad(points[i], points[i + 1], points[i + 2], points[i + 3])
            }
        }
        let local = Point2D(x: point.x - bounds.minX, y: point.y - bounds.minY)
        return localQuads?.contains { $0.contains(local) } == true
    }
    /// Stroke coordinates are local to the annotation's lower-left corner.
    public private(set) var paths: [PDFAnnotationPath]?
    private var originalPaths: [CGPath]?
    fileprivate var storedPen: PDFPenStyle?
    fileprivate var originalPen: PDFPenStyle?
    public var canEditInkAppearance: Bool { type == "Ink" && supportsRedraw }
    public var penStyle: PDFPenStyle? {
        get {
            guard var value = storedPen else { return nil }
            value.width = Double(border?.lineWidth ?? 1)
            return value
        }
        set {
            guard newValue != penStyle else { return }
            storedPen = newValue
            if let newValue, type == "Ink" {
                if border == nil { border = PDFBorder() }
                border?.lineWidth = newValue.width
            }
        }
    }

    public func add(_ path: PDFAnnotationPath) {
        guard type == "Ink" else { return }
        if paths == nil { paths = [] }
        paths?.append(path)
    }

    public func remove(_ path: PDFAnnotationPath) {
        guard let index = paths?.firstIndex(where: { $0 === path }) else { return }
        paths?.remove(at: index)
    }

    // Callers may modify a returned Bezier path in place.
    fileprivate var changedInk: Bool {
        guard let paths else { return false }
        guard let originalPaths, paths.count == originalPaths.count else { return true }
        return !zip(paths, originalPaths).allSatisfy { $0.cgPath == $1 }
    }

    fileprivate func loadInk(_ item: ResourceDict) throws {
        let ink = try require(list(item, "InkList"))
        let count = resourceCount(ink)
        guard (1...2048).contains(count) else { throw PDFUnsupported("ink strokes") }
        var result = [PDFAnnotationPath]()
        var budget = 65536
        for i in 0..<count {
            var array: ResourceList?
            guard resourceArray(ink, i, &array), let array else { throw PDFUnsupported("ink stroke") }
            let n = resourceCount(array)
            guard n >= 2, n.isMultiple(of: 2), n / 2 <= budget else { throw PDFUnsupported("ink points") }
            budget -= n / 2
            let path = CGMutablePath()
            for j in stride(from: 0, to: n, by: 2) {
                let point = try CGPoint(x: number(array, j) - bounds.minX, y: number(array, j + 1) - bounds.minY)
                if j == 0 { path.move(to: point) }
                if j != 0 || n == 2 { path.addLine(to: point) }
            }
            result.append(PDFAnnotationPath(cgPath: path))
        }
        originalPaths = try result.map { try require($0.cgPath.copy()) }
        paths = result
    }

    private func inkStrokes() throws -> [[Point2D]] {
        guard let paths, (1...2048).contains(paths.count) else { throw PDFUnsupported("empty or oversized ink") }
        let box = try PDFGeometry.rect(bounds)
        let tolerance = 0.00001
        var strokes = [[Point2D]]()
        var budget = 65536
        for path in paths {
            try Task.checkCancellation()
            let elements = try PDFGeometry.path(path.cgPath)
            guard !elements.isEmpty, elements.count <= budget else { throw PDFUnsupported("ink path") }
            // InkList is a polyline per subpath. Preserve pen lifts instead
            // of connecting the end of one contour to the next.
            let flat = try PathMeasure.flattened(elements, tolerance: 0.025)
            guard !flat.isEmpty, flat.count <= budget else { throw PDFUnsupported("ink path complexity") }
            budget -= flat.count
            for element in flat {
                switch element {
                case .move(let p), .line(let p):
                    if case .move = element { strokes.append([]) }
                    let point = Point2D(x: box.origin.x + p.x, y: box.origin.y + p.y)
                    guard !strokes.isEmpty, strokes.count <= 2048,
                          point.x >= box.origin.x - tolerance, point.x < box.origin.x + box.size.width + tolerance,
                          point.y >= box.origin.y - tolerance, point.y < box.origin.y + box.size.height + tolerance else {
                        throw PDFUnsupported("ink outside bounds")
                    }
                    strokes[strokes.count - 1].append(point)
                case .close:
                    guard let first = strokes.last?.first else { throw PDFUnsupported("ink close") }
                    strokes[strokes.count - 1].append(first)
                default: throw PDFUnsupported("unflattened ink")
                }
            }
        }
        return strokes
    }

    public static func name(for style: PDFLineStyle) -> String { style.token }
    public static func lineStyle(fromName name: String) -> PDFLineStyle { PDFLineStyle(token: name) ?? .none }

    public var startPoint = CGPoint.zero
    public var endPoint = CGPoint.zero
    public var startLineStyle = PDFLineStyle.none
    public var endLineStyle = PDFLineStyle.none
    private struct Line: Equatable {
        let start, end: CGPoint
        let first, last: PDFLineStyle
    }
    private var line: Line {
        Line(start: startPoint, end: endPoint, first: startLineStyle, last: endLineStyle)
    }
    private var originalLine: Line?
    fileprivate var changedLine: Bool { (type == "Line" || type == "PolyLine") && line != originalLine }

    fileprivate func loadLine(_ item: ResourceDict) throws {
        defer { originalLine = line }
        let coords = try numbers(list(item, "L"), 4)
        startPoint = CGPoint(x: coords[0] - bounds.minX, y: coords[1] - bounds.minY)
        endPoint = CGPoint(x: coords[2] - bounds.minX, y: coords[3] - bounds.minY)
        (startLineStyle, endLineStyle) = try PDFLineStyle.read(item)
        guard !["LL", "LLE", "LLO", "Cap", "CP", "CO", "Measure", "BM"].contains(where: { has(item, $0) })
        else { throw PDFUnsupported("complex line appearance") }
        supportsRedraw = true
    }

    private func absolute(_ point: CGPoint) throws -> CGPoint {
        guard (0...bounds.width).contains(point.x), (0...bounds.height).contains(point.y) else {
            throw PDFUnsupported("line endpoint outside bounds")
        }
        return CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y)
    }

    fileprivate var originalPoints: [NSValue]?
    fileprivate var originalOpacity: Double?
    public var interiorColor: PDFAnnotationColor?
    fileprivate var originalInterior: PDFAnnotationColor?
    private var emptyLineInterior = false
    @_spi(PDFRendering) public fileprivate(set) var needsArrowheadFillRepair = false

    /// Recognize old straight-line appearances that stroked a closed head without filling it.
    /// Custom Forms, painted heads and an explicit empty /IC keep their authored artwork.
    @_spi(PDFRendering) public static func needsArrowheadFillRepair(in dictionary: PDFObjectRef) -> Bool {
        hasStrokeOnlyClosedArrow(.stored(dictionary))
    }

    fileprivate static func hasStrokeOnlyClosedArrow(_ item: ResourceDict) -> Bool {
        guard PDFCore.name(item, "Subtype") == "Line",
              let ends = try? PDFLineStyle.read(item),
              ends.0 == .closedArrow || ends.1 == .closedArrow,
              !has(item, "IC") || (list(item, "IC").map(resourceCount) ?? 0) > 0,
              let (stream, state) = annotationStream(item, key: "N"), state == nil,
              let info = resourceDictionary(stream), PDFCore.name(info, "Subtype") == "Form",
              let data = try? decoded(stream, limit: 64 << 10) else { return false }
        return (try? data.withUnsafeBytes { bytes in
            var lexer = Lexer(data: bytes)
            var strokes = 0
            while let token = try lexer.next() {
                guard case .op(let op) = token else { continue }
                switch op {
                case "S", "s": strokes += 1
                case "q", "Q", "cm", "w", "J", "j", "M", "d", "gs", "ri", "i",
                     "CS", "SC", "G", "RG", "K", "m", "l", "c", "v", "y", "h", "re", "W", "W*", "n":
                    break
                default: return false
                }
            }
            return strokes > 0
        }) ?? false
    }
    public var vertices: [Point2D]?
    public var shapeStyle: PDFShapeStyle?
    fileprivate var originalVertices: [Point2D]?
    fileprivate var originalShape: PDFShapeStyle?
    fileprivate var isVertexShape: Bool { type == "Polygon" || type == "PolyLine" }
    fileprivate var isShape: Bool { type == "Square" || type == "Circle" || type == "Line" || isVertexShape }

    fileprivate func readShape(_ item: ResourceDict, kind: String) throws {
        let pen = try PDFAnnotationStroke.read(item, kind: kind)
        if isVertexShape {
            let list = try require(list(item, "Vertices"))
            let count = resourceCount(list)
            guard (4...16384).contains(count), count.isMultiple(of: 2) else { throw PDFUnsupported("annotation vertices") }
            let coordinates = try numbers(list, count)
            vertices = stride(from: 0, to: count, by: 2).map { Point2D(x: coordinates[$0], y: coordinates[$0 + 1]) }
            originalVertices = vertices
            startLineStyle = pen.start
            endLineStyle = pen.end
            originalLine = line
        }
        if PDFAnnotationStroke.isClosed(kind) {
            var radius: Double = 0
            resourceNumber(item, "SynomancerCornerRadius", &radius)
            let opacity = try interiorColor.map { try colorComponents($0)[3] } ?? 1
            shapeStyle = PDFShapeStyle(borderEffect: pen.cloudIntensity.map { .cloudy(intensity: $0) } ?? .solid,
                cornerRadius: radius, fillOpacity: opacity, hatch: pen.hatch, strokeHidden: pen.hidden)
            originalShape = shapeStyle
            if pen.hidden && has(item, "SynomancerStrokeWidth") {
                border?.lineWidth = pen.width
                originalBorder = border?.copy() as? PDFBorder
            }
        }
    }

    private func shapePen() throws -> PDFAnnotationStroke? {
        guard let type, isShape else {
            guard shapeStyle == nil, vertices == nil else { throw PDFUnsupported("shape attributes") }
            return nil
        }
        guard isVertexShape == (vertices != nil) else { throw PDFUnsupported("annotation vertices") }
        guard isVertexShape || shapeStyle != nil || originalShape != nil else { return nil }
        // Keep ordinary Square/Circle dictionaries on the lossless patch path.
        // A legacy zero-width border can remain even when its fill is cleared.
        if !isVertexShape, let style = shapeStyle, style == originalShape,
           style.borderEffect == .solid, style.cornerRadius == 0, style.hatch.pattern == .none,
           !style.strokeHidden || originalBorder?.lineWidth == 0 { return nil }
        let stroke = try border?.validated(allowZero: PDFAnnotationStroke.isClosed(type))
        var pen = PDFAnnotationStroke(width: stroke?.width ?? 1, dash: stroke?.dash ?? [],
                                      start: startLineStyle, end: endLineStyle)
        if let style = shapeStyle {
            guard PDFAnnotationStroke.isClosed(type), (0...1).contains(style.fillOpacity),
                  (0...min(bounds.width, bounds.height) / 2).contains(style.cornerRadius),
                  style.cornerRadius == 0 || (type == "Square" && style.borderEffect == .solid)
            else { throw PDFUnsupported("shape style") }
            pen.hidden = style.strokeHidden
            pen.hatch = style.hatch
            if case .cloudy(let value) = style.borderEffect { pen.cloudIntensity = value }
            guard !pen.hidden || interiorColor != nil || pen.hatch.pattern != .none else {
                throw PDFUnsupported("invisible shape")
            }
        }
        if let vertices {
            let minCount = type == "Polygon" ? 3 : 2
            guard (minCount...8192).contains(vertices.count),
                  vertices.allSatisfy({ $0.x.isFinite && $0.y.isFinite && bounds.minX - 0.0001 <= $0.x && $0.x <= bounds.maxX + 0.0001 && bounds.minY - 0.0001 <= $0.y && $0.y <= bounds.maxY + 0.0001 }),
                  Set(try vertices.map { try pointString(PDFGeometry.point($0)) }).count >= minCount else { throw PDFUnsupported("invalid vertices") }
        }
        _ = try pen.validated(for: type)
        return pen
    }
    public var border: PDFBorder?
    fileprivate var originalBorder: PDFBorder?
    fileprivate var changedBorder: Bool {
        // A standalone stamp has its entire border in its appearance.
        // A vendor's /BS or /Border may still be present on an imported copy.
        if type == "Stamp", original == nil { return false }
        if let border { return !border.matches(originalBorder) }
        return originalBorder != nil
    }
    fileprivate var supportsRedraw = true

    fileprivate static func value(_ point: CGPoint) -> NSValue {
        #if os(macOS)
        NSValue(point: point)
        #else
        NSValue(cgPoint: point)
        #endif
    }

    private func markupPoints(relative: Bool = false) throws -> [CGPoint] {
        guard let quadrilateralPoints else {
            return [CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY),
                    CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY)]
        }
        guard (4...32768).contains(quadrilateralPoints.count), quadrilateralPoints.count.isMultiple(of: 4)
        else { throw PDFUnsupported("annotation quad count") }
        let encoding = String(cString: Self.value(.zero).objCType)
        return try quadrilateralPoints.map { value in
            guard String(cString: value.objCType) == encoding else { throw PDFUnsupported("annotation point type") }
            #if os(macOS)
            let point = value.pointValue
            #else
            let point = value.cgPointValue
            #endif
            guard point.x.isFinite, point.y.isFinite else { throw PDFUnsupported("annotation point") }
            return relative ? point : CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y)
        }
    }

    fileprivate var assignedColor = false
    public var color: PDFAnnotationColor = .yellow {
        didSet { assignedColor = true }
    }
    fileprivate let navigation = NavigationAction()
    public var action: PDFAction? {
        get { navigation.action }
        set { navigation.action = newValue }
    }
    public var destination: PDFDestination? {
        get { navigation.destination }
        set { navigation.destination = newValue }
    }
    public var url: URL? {
        get { (action as? PDFActionURL)?.url }
        set { action = newValue.map(PDFActionURL.init(url:)) }
    }

    fileprivate let name: String
    private(set) var annotationName: String?
    private var originalName: String?
    fileprivate var defaultAppearance: String?
    fileprivate var defaultStyle: String?
    fileprivate var originalDefaultStyle: String?
    fileprivate var generatedDefaultStyle = false
    private var legacyKeys = [String: String]()
    private var originalKeys = [String: String]()
    var draft = WidgetDraft()
    fileprivate var originalWidgetText: WidgetTextStyle?
    private var widgetFontName: String?
    private var widgetInk: PDFAnnotationColor?

    fileprivate func readWidgetText(_ item: ResourceDict, defaults: ResourceDict?) {
        guard let info = try? WidgetInfo(item),
              info.field.type == "Tx" || info.field.type == "Ch" || (info.field.type == "Btn" && info.flags & 65536 != 0),
              let style = try? WidgetTextStyle.read(info, defaults: defaults) else { return }
        let c = style.color
        let rgb: [Double]
        switch c.count {
        case 1: rgb = Array(repeating: c[0], count: 3)
        case 3: rgb = c
        case 4: rgb = c.prefix(3).map { 1 - min(1, $0 + c[3]) }
        default: return
        }
        if (4...144).contains(style.size) {
            font = PDFAnnotationFont(name: style.font, size: style.size) ?? .systemFont(ofSize: style.size)
        }
        fontColor = PDFAnnotationColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        alignment = [.left, .center, .right][style.alignment]
        defaultAppearance = info.source("DA", defaults: defaults).flatMap { string($0, "DA", limit: 4096) }
        originalWidgetText = style
        widgetFontName = font?.fontName
        widgetInk = fontColor
        textDirty = false
    }

    func widgetTextStyle() throws -> WidgetTextStyle {
        let q = alignment == .center ? 1 : alignment == .right ? 2 : 0
        var style = originalWidgetText ?? WidgetTextStyle(font: "Helvetica", resource: nil, size: 0,
                                                         color: [0], alignment: 0)
        if isNewWidget { style.resource = nil }
        if widgetFontName != font?.fontName || originalWidgetText == nil {
            style.font = font?.fontName ?? "Helvetica"
            style.resource = nil
        }
        if let font { style.size = Double(font.pointSize) }
        else if widgetFontName != nil { style.size = 0 }
        style.alignment = q
        if widgetInk != fontColor {
            style.color = [0]
            if let fontColor {
                let c = try colorComponents(fontColor)
                guard c[3] == 1 else { throw PDFUnsupported("transparent widget text") }
                style.color = Array(c.prefix(3))
            }
        }
        return style
    }

    var widgetLook: PDFAppearanceCharacteristics?
    fileprivate var originalLook: WidgetAppearance?
    fileprivate var invalidLook = false
    // Reader restrictions can tighten, but never relax, the source field flags.
    private var sessionReadOnly = false
    private var editedComb: Bool?
    var isNewWidget: Bool { type == "Widget" && original == nil }
    fileprivate var original: (index: Int, kind: String, bounds: CGRect, contents: String?, color: PDFAnnotationColor)?

    #if os(macOS)
    public convenience init(bounds: CGRect) {
        let subtype = Self.legacySubtype
        self.init(bounds: bounds, forType: subtype ?? .init(rawValue: ""))
        if subtype == nil { subtypeName = nil }
        if subtype == .highlight {
            quadrilateralPoints = [CGPoint(x: 0, y: bounds.height), CGPoint(x: bounds.width, y: bounds.height),
                                   .zero, CGPoint(x: bounds.width, y: 0)].map(Self.value)
        }
        if subtype == .widget {
            if self is PDFAnnotationButtonWidget {
                widgetFieldType = .button
                fieldName = "button0"
            } else if self is PDFAnnotationChoiceWidget {
                widgetFieldType = .choice
                fieldName = "choice0"
                choices = []
                isListChoice = true
                font = NSFont(name: "Helvetica", size: 12)
            } else {
                fieldName = "text0"
            }
        }
        if subtype == .freeText || (subtype == .widget && font == nil) {
            font = .systemFont(ofSize: NSFont.systemFontSize)
        }
        if subtype == .freeText || subtype == .widget { fontColor = .black }
    }

    public convenience init(dictionary: [AnyHashable: Any], for page: PDFPage?) {
        func field(_ key: PDFAnnotationKey) -> Any? { dictionary[key] ?? dictionary[key.rawValue] }
        let value = field(.subtype)
        guard let token = (value as? PDFAnnotationSubtype)?.rawValue ?? value as? String,
              !token.drop(while: { $0 == "/" }).isEmpty,
              let rect = field(.rect) as? CGRect, !rect.isEmpty, !rect.isInfinite else {
            self.init(bounds: .zero)
            return
        }
        self.init(bounds: rect, forType: .init(rawValue: token), withProperties: dictionary)
        page?.addAnnotation(self)
    }

    /// Drop authored overrides only when the semantic annotation can still be drawn.
    /// Appearance-only signatures and form controls retain their source artwork.
    open func removeAllAppearanceStreams() {
        guard type == "Link" || (supportsRedraw && !opaqueStamp && type != "Widget" && type != "Popup"),
              originalFlags & (64 | 128 | 512) == 0,
              (hasSourceAppearanceDictionary && !discardStreams) || appearance != nil || importedAppearance != nil else { return }
        discardStreams = true
        hasAppearanceStream = false
        importedAppearance = nil
        stampState = nil
        appearance = nil
        forceAppearance = type != "Link"
    }

    open var mouseUpAction: PDFAction? {
        get { action }
        set { action = newValue }
    }

    open var toolTip: String? {
        if let contents { return contents }
        if let url { return url.absoluteString }
        if let label = destination?.page?.label { return "Go to page \(label)" }
        guard let named = action as? PDFActionNamed else { return nil }
        switch named.name {
        case .nextPage: return "Go to next page"
        case .previousPage: return "Go to previous page"
        case .firstPage: return "Go to first page"
        case .lastPage: return "Go to last page"
        case .goBack: return "Go back"
        case .goForward: return "Go forward"
        case .find: return "Find"
        case .print: return "Print"
        default: return nil
        }
    }
    #endif

    public required init(bounds: CGRect, forType subtype: PDFAnnotationSubtype, withProperties properties: [AnyHashable: Any]? = nil) {
        name = UUID().uuidString
        self.frame = bounds
        subtypeName = String(subtype.rawValue.drop(while: { $0 == "/" }))
        super.init()
        configureSubtype(properties: properties)
        if let value = properties?[PDFAnnotationKey.action] ?? properties?["/A"] {
            _ = setValue(value, forAnnotationKey: .action)
        } else if let target = (properties?[PDFAnnotationKey.destination] ?? properties?["/Dest"]) as? PDFDestination,
                  type == "Link" {
            destination = target
        }
        readProperties(properties)
    }

    private func configureSubtype(properties: [AnyHashable: Any]?) {
        originalMarkup = markupStyle
        if type == "Redact" { color = .red; assignedColor = false }
        if type == "Stamp" {
            stampName = (properties?[PDFAnnotationKey.iconName] ?? properties?["/Name"]) as? String
            color = .black
            assignedColor = false
        }
        if type == "Text" {
            let value = properties?[PDFAnnotationKey.iconName] ?? properties?["/Name"]
            let token = (value as? PDFAnnotationTextIconType)?.rawValue ?? (value as? String)
            iconType = token.flatMap(PDFTextAnnotationIconType.init(name:)) ?? .note
        }
        if isShape || type == "Ink" { border = PDFBorder() }
        if type == "Line" {
            startPoint = CGPoint(x: 0.5, y: 0.5)
            endPoint = CGPoint(x: bounds.width - 0.5, y: bounds.height - 0.5)
        }
    }

    private func readProperties(_ properties: [AnyHashable: Any]?) {
        if let value = (properties?[PDFAnnotationKey.flags] ?? properties?["/F"]) as? NSNumber,
           let flags = Int(exactly: value), (0...1_000_000).contains(flags) {
            annotationFlags = flags
        }
        userName = (properties?[PDFAnnotationKey.textLabel] ?? properties?["/T"]) as? String
        modificationDate = (properties?[PDFAnnotationKey.date] ?? properties?["/M"]) as? Date
        contents = (properties?[PDFAnnotationKey.contents] ?? properties?["/Contents"]) as? String
        for key in [PDFAnnotationKey.name, .color, .interiorColor, .border, .borderStyle, .open, .quadPoints,
                    .linePoints, .lineEndingStyles, .highlightingMode, .quadding, .defaultAppearance, .widgetAppearanceDictionary,
                    .init(rawValue: "/SignType"), .init(rawValue: "/SynomancerSignature"),
                    .init(rawValue: "/SynoSignType"), .init(rawValue: "/ReaddleSignType"), .init(rawValue: "/ReaddleStampText")] {
            if let value = properties?[key] ?? properties?[key.rawValue] { _ = setValue(value, forAnnotationKey: key) }
        }
    }

    /// A standalone copy can be inserted as a new annotation. Keep its
    /// destination, but never its page, file index or incremental edit history.
    open func copy(with zone: NSZone? = nil) -> Any {
        let result = PDFAnnotation(copying: self, remapping: nil)
        if let panel {
            result.panel = PDFAnnotation(copying: panel, remapping: nil)
            result.panel?.popupOwner = result
        }
        return result
    }

    private init(copying item: PDFAnnotation, remapping documents: (PDFDocument, PDFDocument)?) {
        name = documents == nil ? UUID().uuidString : item.name
        frame = item.frame
        super.init()
        populate(from: item, remapping: documents)
    }

    public static var supportsSecureCoding: Bool { true }

    public required init?(coder: NSCoder) {
        guard let decoded = AnnotationCoding.decode(coder) else { return nil }
        let item = decoded.annotation
        name = UUID().uuidString
        frame = item.frame
        super.init()
        populate(from: item, remapping: nil)
        annotationName = decoded.identifier
        if let panel = item.panel {
            self.panel = PDFAnnotation(copying: panel, remapping: nil)
            self.panel?.popupOwner = self
        }
    }

    open func encode(with coder: NSCoder) {
        AnnotationCoding.encode(self, with: coder)
    }

    private func populate(from item: PDFAnnotation, remapping documents: (PDFDocument, PDFDocument)?) {
        vertices = item.vertices
        originalVertices = item.originalVertices
        shapeStyle = item.shapeStyle
        originalShape = item.originalShape
        noteStyle = item.noteStyle
        originalNoteStyle = item.originalNoteStyle
        isHandwrittenSignature = item.isHandwrittenSignature
        leader = item.leader
        baseTextStyle = item.baseTextStyle
        nativeRotation = item.rotation
        font = item.font
        requestedFont = item.requestedFont
        fontColor = item.fontColor
        alignment = item.alignment
        textDirty = item.textDirty
        explicitOpacity = item.explicitOpacity
        forceAppearance = item.forceAppearance
        hasSourceAppearanceDictionary = item.hasSourceAppearanceDictionary
        discardStreams = item.discardStreams
        subtypeName = item.type
        originalMarkup = item.originalMarkup
        contents = item.contents
        originalOpen = item.originalOpen
        isOpen = item.isOpen
        stampName = item.stampName
        originalStampName = item.originalStampName
        vectorDesign = item.vectorDesign
        storedImage = item.storedImage
        imageSource = item.imageSource
        typedFont = item.typedFont
        stampDirty = item.stampDirty
        incompatibleStamp = item.incompatibleStamp
        opaqueStamp = item.opaqueStamp
        stampOrigin = item.stampOrigin
        sourceRotation = item.sourceRotation
        stampState = item.stampState
        originalStampState = item.originalStampState
        namedStamp = item.namedStamp
        iconType = item.iconType
        originalIcon = item.originalIcon
        modificationDate = item.modificationDate
        annotationFlags = item.annotationFlags
        originalFlags = item.originalFlags
        sessionReadOnly = documents != nil && item.sessionReadOnly
        layerVisible = item.layerVisible
        author = item.author
        originalAuthor = item.originalAuthor
        originalDate = item.originalDate
        quadrilateralPoints = item.quadrilateralPoints
        if documents != nil { linkQuadRegions = item.linkQuadRegions }
        nativeAppearance = item.appearance
        hasAppearanceStream = item.hasAppearanceStream
        importedAppearance = item.importedAppearance
        originalAppearance = item.originalAppearance
        originalPaths = item.originalPaths
        storedPen = item.storedPen
        originalPen = item.originalPen
        startPoint = item.startPoint
        endPoint = item.endPoint
        startLineStyle = item.startLineStyle
        endLineStyle = item.endLineStyle
        originalLine = item.originalLine
        originalPoints = item.originalPoints
        underlineStyle = item.underlineStyle
        originalUnderline = item.originalUnderline
        originalOpacity = item.originalOpacity
        interiorColor = item.interiorColor
        originalInterior = item.originalInterior
        emptyLineInterior = item.emptyLineInterior
        needsArrowheadFillRepair = item.needsArrowheadFillRepair
        supportsRedraw = item.supportsRedraw
        color = item.color
        assignedColor = item.assignedColor
        annotationName = documents == nil ? nil : item.annotationName
        originalName = documents == nil ? nil : item.originalName
        defaultAppearance = item.defaultAppearance
        defaultStyle = item.defaultStyle
        originalDefaultStyle = documents == nil ? nil : item.originalDefaultStyle
        generatedDefaultStyle = item.generatedDefaultStyle
        legacyKeys = item.legacyKeys
        originalKeys = item.originalKeys
        draft = item.draft
        isHighlighted = item.isHighlighted
        highlightingMode = item.highlightingMode
        originalHighlightingMode = item.originalHighlightingMode
        widgetLook = item.widgetLook?.copy() as? PDFAppearanceCharacteristics
        originalLook = item.originalLook
        editedComb = documents == nil ? nil : item.editedComb
        originalWidgetText = item.originalWidgetText
        widgetFontName = item.widgetFontName
        widgetInk = item.widgetInk
        invalidLook = item.invalidLook
        original = item.original
        paths = item.paths?.map { $0.copy() as! PDFAnnotationPath }
        border = item.border?.copy() as? PDFBorder
        originalBorder = item.originalBorder?.copy() as? PDFBorder
        navigation.duplicate(item.navigation, remapping: documents)
        if documents == nil {
            if item.original?.color == item.color { assignedColor = false }
            original = nil
            originalAuthor = nil
            originalDate = nil
            originalFlags = 0
            originalBorder = nil
            originalPaths = nil
            originalLine = nil
            originalPoints = nil
            originalInterior = nil
            layerVisible = true
            if type == "Widget", item.original != nil {
                draft = WidgetDraft(copying: item, choice: item.widget { info in info.field.choice } ?? nil)
            }
        }
    }

    static func duplicate(_ marks: [PDFAnnotation]?, on page: PDFPage,
                          from source: PDFDocument, into target: PDFDocument) -> [PDFAnnotation]? {
        // A popup can be both a page entry and a child. Deleted popups
        // still belong to the original state used by the incremental writer.
        var copies = [ObjectIdentifier: PDFAnnotation]()
        func clone(_ item: PDFAnnotation) -> PDFAnnotation {
            let key = ObjectIdentifier(item)
            if let existing = copies[key] { return existing }
            let result = PDFAnnotation(copying: item, remapping: (source, target))
            copies[key] = result
            return result
        }
        return marks?.map { item in
            let result = clone(item)
            result.attachedPage = page
            result.panel = item.panel.map(clone)
            result.originalPanel = item.originalPanel.map(clone)
            result.popupOwner = item.popupOwner.map(clone)
            return result
        }
    }

    static func shapeColor(_ item: ResourceDict, key: String, alpha: Double) throws -> PDFAnnotationColor? {
        guard let ink = try PDFInkColor.read(item, key: key) else { return nil }
        return PDFAnnotationColor(red: ink.r, green: ink.g, blue: ink.b, alpha: alpha)
    }

    fileprivate func loadShapeColors(_ item: ResourceDict) throws {
        let opacity = originalOpacity ?? 1
        var fillOpacity = opacity
        if has(item, "ca") {
            guard resourceNumber(item, "ca", &fillOpacity), (0...1).contains(fillOpacity) else {
                throw PDFUnsupported("shape fill opacity")
            }
        }
        interiorColor = try Self.shapeColor(item, key: "IC", alpha: fillOpacity)
        color = try Self.shapeColor(item, key: "C", alpha: opacity)
            ?? PDFAnnotationColor(red: 0, green: 0, blue: 0, alpha: has(item, "C") ? 0 : opacity)
        if type == "Line" {
            emptyLineInterior = list(item, "IC").map(resourceCount) == 0
            if !has(item, "IC"), startLineStyle == .closedArrow || endLineStyle == .closedArrow {
                let stroke = try Self.shapeColor(item, key: "C", alpha: fillOpacity)
                interiorColor = stroke ?? (has(item, "C") ? nil : color)
            }
        }
        originalInterior = interiorColor
    }

    func colorComponents(_ input: PDFAnnotationColor? = nil) throws -> [Double] {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let components = (input ?? color).cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components,
              components.count == 4 else { throw PDFUnsupported("annotation bounds or color") }
        return components.map { Double($0) }
    }

    private func validateNote() throws {
        if let noteStyle {
            guard type == "Text", (6...48).contains(noteStyle.size), Int(exactly: noteStyle.size) != nil else {
                throw PDFUnsupported("note size or subtype")
            }
        }
    }

    fileprivate var unsupportedRotation: Bool { rotation != 0 && type != "Stamp" && type != "FreeText" }

    public func validate() throws {
        guard !unsupportedRotation else { throw PDFUnsupported("annotation rotation") }
        try validateNote()
        if appearance != nil, !supportsRedraw || type == "Widget" || type == "Link" || type == "Popup" {
            throw PDFUnsupported("annotation appearance subtype")
        }
        if let underlineStyle {
            guard type == "Squiggly" else { throw PDFUnsupported("wave subtype") }
            try underlineStyle.validate()
        }
        guard !incompatibleStamp, [0, 90, 180, 270].contains(rotation) else { throw PDFUnsupported("stamp content or rotation") }
        if type == "Stamp" {
            if opaqueStamp {
                if original == nil {
                    guard let stampOrigin, importedAppearance != nil, appearance == originalAppearance,
                          !forceAppearance, explicitOpacity == nil, stampName == originalStampName,
                          isHandwrittenSignature || color == stampOrigin.color,
                          !bounds.isEmpty, !bounds.isInfinite else { throw PDFUnsupported("preserve imported stamp") }
                }
                return
            }
            if imageSource != nil { _ = try imageDesign() }
            if vectorDesign == nil && storedImage == nil && imageSource == nil { _ = try stampDesign() }
        }
        if type == "Ink" {
            guard supportsRedraw else { throw PDFUnsupported("imported ink appearance") }
            if let penStyle { try penStyle.validate(counts: inkStrokes().map(\.count)) }
            else if isHandwrittenSignature { _ = try inkStrokes() }
        } else if storedPen != nil { throw PDFUnsupported("pen subtype") }
        guard !bounds.isEmpty, !bounds.isInfinite, (0...1).contains(opacity) else {
            throw PDFUnsupported("annotation bounds or opacity")
        }
        _ = try shapePen()
        if type != "FreeText", textDirty || baseTextStyle != nil || leader != nil {
            throw PDFUnsupported("text attributes on non-text annotation")
        }
        if type == "FreeText", baseTextStyle != nil || textDirty { _ = try resolvedTextStyle() }
    }

    public func regenerateAppearance() throws {
        guard supportsRedraw else { throw PDFUnsupported("imported appearance") }
        let snapshot = try snapshot((attachedPage?.index ?? 0) + 1)
        if case .styledText(let box, let text, let style) = snapshot.action {
            _ = try StyledText(text, frame: box, style: style, map: .identity, opacity: opacity)
        }
        forceAppearance = true
    }

    /// Build the native appearance and dictionary for a library snapshot.
    @_spi(PDFRendering) public func snapshot(forPage number: Int) throws -> PDFSnapshotAnnotation {
        guard number > 0 else { throw PDFUnsupported("annotation page") }
        return try snapshot(number)
    }

    fileprivate func snapshot(_ number: Int) throws -> PDFSnapshotAnnotation {
        try validate()
        guard let type, !bounds.isEmpty, !bounds.isInfinite else { throw PDFUnsupported("annotation bounds") }
        let components = try colorComponents()
        let ink = PDFInkColor(red: components[0], green: components[1], blue: components[2])
        var alpha = components[3]
        let stroke = try type == "Stamp" ? nil : border?.validated(allowZero: type == "FreeText" || (isShape && type != "Line"))
        let borderWidth = stroke?.width ?? 1
        let action: PDFPageEdit
        if let style = PDFMarkupStyle(rawValue: type) {
            action = try PDFSnapshotAnnotation.markup(style, points: markupPoints(), color: ink)
            if style == .highlight { alpha *= 0.32 }
        } else {
            switch type {
            case "Stamp":
                if let image = try imageDesign() {
                    let tint = isHandwrittenSignature && (original.map { color != $0.color } ?? assignedColor)
                    action = try .imageStamp(in: bounds, image: tint ? image.tinted(ink) : image,
                                             signature: isHandwrittenSignature, rotation: rotation)
                } else if let design = vectorDesign {
                    let vector = try PDFVectorStamp(name: design.name, label: design.label, detail: design.detail,
                                                    rotation: rotation, color: ink)
                    action = .vectorStamp(in: bounds, stamp: vector)
                } else {
                    let design = try stampDesign()
                    let stamp = try PDFVectorStamp(name: "Named", label: design.label, rotation: rotation, color: ink)
                    action = .vectorStamp(in: bounds, stamp: stamp)
                }
            case "Text": action = .note(at: CGPoint(x: bounds.midX, y: bounds.midY), text: contents ?? "", color: ink)
            case "FreeText":
                if baseTextStyle != nil || textDirty {
                    action = try .styledText(in: leader.map { try PDFGeometry.rect($0.textBounds) } ?? bounds, text: contents ?? "", style: try resolvedTextStyle())
                    alpha = 1
                } else {
                    action = .freeText(in: bounds, text: contents ?? "", size: 12, color: ink)
                }
            case "Ink":
                let paths = try inkStrokes().map { try $0.map(PDFGeometry.point) }
                action = .ink(paths: paths, width: borderWidth, color: ink)
            case "Line":
                action = try .line(from: absolute(startPoint), to: absolute(endPoint), arrow: false,
                                   width: borderWidth, color: ink)
            case "PolyLine", "Polygon":
                action = .polyline(points: try require(vertices).map(PDFGeometry.point), closed: type == "Polygon", width: borderWidth, color: ink)
            case "Square": action = .square(bounds, width: borderWidth, color: ink)
            case "Circle": action = .ellipse(bounds, width: borderWidth, color: ink)
            default: throw PDFUnsupported("annotation subtype")
            }
        }
        if type != "Text", let originalOpacity, components[3] == 1 {
            if let originalMarkup, let markupStyle {
                alpha = markupStyle.opacity(from: originalMarkup, alpha: originalOpacity)
            } else { alpha = originalOpacity }
        }
        if let explicitOpacity { alpha = explicitOpacity }
        var result = PDFSnapshotAnnotation(page: number, name: name, bounds: bounds, contents: contents ?? "",
                                           author: userName ?? "", modified: try checkedDate(), opacity: alpha, action: action)
        result.explicitName = annotationName
        result.defaultAppearance = defaultAppearance
        if type == "FreeText", defaultStyle != originalDefaultStyle || (defaultStyle != nil && !generatedDefaultStyle) {
            result.defaultStyle = .explicit(defaultStyle)
        }
        result.legacyKeys = legacyKeys
        result.noteStyle = noteStyle
        result.appearance = appearance
        result.underlineStyle = underlineStyle
        result.penStyle = penStyle
        result.isHandwrittenSignature = isHandwrittenSignature
        if type == "Stamp" {
            result.stampBorder = try? border?.validated(allowZero: true)
            if opaqueStamp {
                guard let stampOrigin, let importedAppearance else { throw PDFUnsupported("missing stamp artwork") }
                let turn = (rotation - sourceRotation + 360) % 360
                result.importedStamp = try importedAppearance.stampArtwork(bounds: stampOrigin.bounds,
                    degrees: turn == 270 ? -90 : turn, tint: color == stampOrigin.color ? nil : ink)
                result.stampToken = stampName == nil ? nil : try stampDesign().token
            } else {
                result.authoredStamp = true
                result.signatureFont = typedFont
                if vectorDesign == nil && storedImage == nil && imageSource == nil { result.stampToken = try stampDesign().token }
            }
        }
        if original == nil, case .write(let window) = try popupChange() { result.popup = window }
        if type == "Text" { result.openNote = panel?.isOpen ?? isOpen }
        result.annotationFlags = annotationFlags
        result.omitAuthor = userName == nil
        if type == "Text" {
            result.noteIcon = iconType
            result.keepStrokeColor = original?.color == color
        }
        if type == "Line" {
            result.lineEnds = (startLineStyle, endLineStyle)
            result.emptyLineInterior = emptyLineInterior && interiorColor == nil
        }
        if type == "Ink" || isShape {
            result.stroke = stroke ?? AnnotationStroke(width: 1, dash: [])
            result.replaceBorder = changedBorder
        }
        if isShape {
            result.pen = try shapePen()
            result.cornerRadius = shapeStyle?.cornerRadius ?? 0
            result.replaceInterior = interiorColor != originalInterior || shapeStyle != originalShape
            result.keepStrokeColor = original?.color == color
            if let interiorColor {
                let rgba = try colorComponents(interiorColor)
                let rgb = try rgba.prefix(3).map(numberString).joined(separator: " ")
                let useColorAlpha = interiorColor != originalInterior && shapeStyle?.fillOpacity == originalShape?.fillOpacity
                result.interior = (rgb, useColorAlpha ? rgba[3] : (shapeStyle?.fillOpacity ?? rgba[3]))
            }
        }
        return result
    }
}

extension PDFAnnotation {
    // Resolve using the original annotation index. Ordinary annotation edits
    // remain pending until serialization and cannot shift this index.
    private func widget<T>(_ body: (WidgetInfo) -> T) -> T? {
        guard type == "Widget", let page = attachedPage, let original else { return nil }
        if let source = page.pageRef {
            guard let record = source.dictionary["Annots"]?[original.index],
                  let info = try? record.widgetInfo() else { return nil }
            return body(info)
        }
        return resourceWidget { info, _ in body(info) }
    }

    private func resourceWidget<T>(_ body: (WidgetInfo, ResourceDict) -> T) -> T? {
        guard type == "Widget", let page = attachedPage, let original else { return nil }
        guard let node = page.pageRef?.dictionary["Annots"]?[original.index] else { return nil }
        let entry = ResourceDict.stored(node)
        guard let info = try? WidgetInfo(entry) else { return nil }
        return body(info, entry)
    }

    private func setLook<Value>(_ key: ReferenceWritableKeyPath<PDFAppearanceCharacteristics, Value?>, _ value: Value?) {
        guard type == "Widget", !invalidLook, value != nil || widgetLook != nil else { return }
        let style = widgetLook ?? PDFAppearanceCharacteristics()
        style[keyPath: key] = value
        widgetLook = style
    }

    public var caption: String? {
        get { widgetLook?.caption }
        set { setLook(\.caption, newValue) }
    }

    public var backgroundColor: PDFAnnotationColor? {
        get { widgetLook?.backgroundColor }
        set { setLook(\.backgroundColor, newValue) }
    }

    public var widgetFieldType: PDFAnnotationWidgetSubtype {
        get {
            if isNewWidget { return draft.type }
            return widget { info in PDFAnnotationWidgetSubtype(rawValue: "/" + info.field.type) } ?? .init(rawValue: "")
        }
        set {
            guard isNewWidget, draft.type != newValue else { return }
            draft.type = newValue
            if newValue == .button, widgetLook == nil {
                backgroundColor = PDFAnnotationColor(white: 0.75, alpha: 1)
            }
        }
    }
    public var fieldName: String? {
        get {
            if isNewWidget { return draft.name }
            return widget { info in info.field.name }
        }
        set { if isNewWidget { draft.name = newValue } }
    }
    public var isActivatableTextField: Bool {
        type == "Widget" && widgetFieldType == .text && visibleForDrawing && !isReadOnly
    }
    public var isPasswordField: Bool { isNewWidget ? draft.password : widget { info in info.field.password } ?? false }
    public var isReadOnly: Bool {
        get {
            if isNewWidget { return draft.readOnly }
            if sessionReadOnly { return true }
            return widget { info in info.flags & 1 != 0 } ?? false
        }
        set {
            if isNewWidget { draft.readOnly = newValue }
            else if type == "Widget" { sessionReadOnly = newValue }
        }
    }
    public var isMultiline: Bool {
        get {
            if isNewWidget { return draft.multiline }
            return widget { info in info.flags & 4096 != 0 } ?? false
        }
        set { if isNewWidget { draft.multiline = newValue } }
    }
    public var hasComb: Bool {
        get {
            if isNewWidget { return draft.comb }
            return editedComb ?? widget { info in info.flags & 16_777_216 != 0 } ?? false
        }
        set {
            if isNewWidget { draft.comb = newValue }
            else if widgetFieldType == .text, !isReadOnly, !isPasswordField,
                    let old = widget({ info in info.flags & 16_777_216 != 0 }) {
                editedComb = old == newValue ? nil : newValue
            }
        }
    }
    public var maximumLength: Int {
        get {
            if isNewWidget { return draft.limit }
            return widget { $0.maximumLength } ?? 0
        }
        set { if isNewWidget { draft.limit = newValue } }
    }
    public var isListChoice: Bool {
        get {
            if isNewWidget { return draft.list }
            return widget { info in info.field.choice?.isCombo == false } ?? false
        }
        set { if isNewWidget { draft.list = newValue } }
    }
    public var choices: [String]? {
        get {
            if isNewWidget { return draft.choices }
            return widget { info in info.field.choice?.options.map(\.label) } ?? nil
        }
        set { if isNewWidget { draft.choices = newValue } }
    }
    public var values: [String]? {
        get {
            if isNewWidget { return draft.values }
            return widget { info in info.field.choice?.options.filter(\.explicitExport).map(\.value) } ?? nil
        }
        set { if isNewWidget { draft.values = newValue } }
    }
    public var widgetDefaultStringValue: String? {
        get {
            if isNewWidget { return draft.defaultValue }
            return widget { $0.defaultString } ?? nil
        }
        set { if isNewWidget { draft.defaultValue = newValue } }
    }
    public var widgetControlType: PDFWidgetControlType {
        get {
            if isNewWidget { return draft.control }
            return widget { info in
                if info.field.isRadioButton { return PDFWidgetControlType.radioButtonControl }
                if info.field.isCheckbox { return .checkBoxControl }
                return info.field.type == "Btn" ? .pushButtonControl : .unknownControl
            } ?? .unknownControl
        }
        set { if isNewWidget { draft.control = newValue } }
    }
    public var allowsToggleToOff: Bool {
        get {
            if isNewWidget { return draft.toggle }
            return widget { info in info.field.allowsDeselect } ?? false
        }
        set { if isNewWidget { draft.toggle = newValue } }
    }
    public var radiosInUnison: Bool {
        get {
            if isNewWidget { return draft.unison }
            return widget { info in info.flags & 33554432 != 0 } ?? false
        }
        set { if isNewWidget { draft.unison = newValue } }
    }
    public var buttonWidgetStateString: String {
        get {
            if isNewWidget { return draft.on }
            return resourceWidget { _, item in
                guard let ap = dict(item, "AP"), let states = dict(ap, "N") else { return "Yes" }
                return states.storedValue.keys?.first { $0 != "Off" } ?? "Yes"
            } ?? "Yes"
        }
        set { if isNewWidget { draft.on = newValue } }
    }
    public var buttonWidgetState: PDFWidgetCellState {
        get {
            if isNewWidget { return draft.state }
            return widget { info in
                guard info.field.isCheckbox || info.field.isRadioButton else { return PDFWidgetCellState.mixedState }
                return info.field.isSelected ? .onState : .offState
            } ?? .mixedState
        }
        set {
            if isNewWidget { draft.state = newValue; return }
            guard !sessionReadOnly, newValue != .mixedState, let index = original?.index, let page = attachedPage,
                  buttonWidgetState != .mixedState, newValue != buttonWidgetState else { return }
            try? page.editingDocument?.updateWidget(.init(page: page.index + 1,
                action: .setChecked(index: index, value: newValue == .onState)))
        }
    }
    public var widgetStringValue: String? {
        get {
            if isNewWidget { return draft.value }
            return widget { info -> String? in
                if let choice = info.field.choice { return choice.labels.count == 1 ? choice.labels.first : "" }
                return info.field.value
            } ?? nil
        }
        set {
            if isNewWidget { draft.value = newValue; return }
            guard !sessionReadOnly, let page = attachedPage, let index = original?.index, let field = widget({ info in info.field }) else { return }
            let value = newValue ?? ""
            let action: PDFPageEdit
            if let choice = field.choice {
                if value.isEmpty { action = .setChoice(index: index, indices: []) }
                else if let i = choice.options.firstIndex(where: { $0.label == value })
                    ?? choice.options.firstIndex(where: { $0.value == value }) {
                    action = .setChoice(index: index, indices: [i])
                } else if choice.isEditable { action = .setText(index: index, value: value) }
                else { return }
            } else if field.type == "Tx", !field.password {
                action = .setText(index: index, value: value)
            } else if field.isCheckbox || field.isRadioButton {
                guard value == buttonWidgetStateString || value == "Off" || value.isEmpty else { return }
                buttonWidgetState = value == buttonWidgetStateString ? .onState : .offState
                return
            } else { return }
            try? page.editingDocument?.updateWidget(.init(page: page.index + 1, action: action))
        }
    }
}

public struct PDFAreaOfInterest: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let pageArea = Self(rawValue: 1 << 0)
    public static let textArea = Self(rawValue: 1 << 1)
    public static let annotationArea = Self(rawValue: 1 << 2)
    public static let linkArea = Self(rawValue: 1 << 3)
    public static let controlArea = Self(rawValue: 1 << 4)
    public static let textFieldArea = Self(rawValue: 1 << 5)
    public static let iconArea = Self(rawValue: 1 << 6)
    public static let popupArea = Self(rawValue: 1 << 7)
    public static let imageArea = Self(rawValue: 1 << 8)
    public static let anyArea = Self(rawValue: Int.max)
}

extension PDFPage {
    @_spi(PDFRendering) public func areas(at point: Point2D) -> PDFAreaOfInterest {
        guard let user = try? PDFGeometry.point(point) else { return [] }
        var result: PDFAreaOfInterest = .pageArea
        if let content = try? readingPage(), let map = try? reader.geometry(index + 1).userToPage {
            let location = user.applying(map)
            if content.position(at: location, tolerance: 0) != nil { result.insert(.textArea) }
            if let p = try? PDFGeometry.point(location), content.imageAreas.contains(where: { $0.contains(p) }) {
                result.insert(.imageArea)
            }
        }
        guard let mark = annotation(at: user) else { return result }
        result.insert(.annotationArea)
        switch mark.type {
        case "Link": result.insert(.linkArea)
        case "Text": result.insert(.iconArea)
        case "Widget" where !mark.isReadOnly:
            switch mark.widgetFieldType {
            case .text: result.insert(.textFieldArea)
            case .button, .choice: result.insert(.controlArea)
            default: break
            }
        default: break
        }
        return result
    }

    private func loadAnnotations() throws -> [PDFAnnotation] {
        guard let pageRef, let entries = list(ResourceDict.stored(pageRef.dictionary), "Annots") else { return [] }
        let snapshot = reader
        let layers = PageLayers(.stored(pageRef))
        let count = resourceCount(entries)
        guard count <= 4096 else { throw PDFUnsupported("annotation count") }
        var result = [PDFAnnotation]()
        var destinations: [Data: PDFObjectRef]?
        var panels = [ResourceDict: PDFAnnotation]()
        var owners = [(PDFAnnotation, ResourceDict, ResourceDict)]()
        for i in 0..<count {
            var item: ResourceDict?
            guard resourceDictionary(entries, i, &item), let item, let kind = name(item, "Subtype") else {
                throw PDFUnsupported("annotation dictionary")
            }
            let record = item.storedValue
            let r = try record.coordinates("Rect", count: 4)
            let box = CGRect(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1]).standardized
            let field = kind == "Widget" && document?.usesAnnotationFactory == true ? try? record.field().type : nil
            let annotationClass = document?.annotationClass(for: kind, field: field) ?? PDFAnnotation.self
            let mark = annotationClass.init(bounds: box, forType: .init(rawValue: kind), withProperties: nil)
            guard snapshot === reader, self.pageRef === pageRef, mark.attachedPage == nil else {
                throw PDFUnsupported("page changed during annotation initialization")
            }
            mark.attachedPage = self
            let normal = annotationStream(item, key: "N")
            mark.hasSourceAppearanceDictionary = dict(item, "AP") != nil
            mark.hasAppearanceStream = normal != nil
            if kind == "Stamp" {
                mark.stampState = normal?.state
                mark.originalStampState = normal?.state
            }
            if !reader.isEncrypted, reader.allowsCopying, let normal, normal.state == nil || kind == "Stamp",
               let form = resourceDictionary(normal.stream), name(form, "Subtype") == "Form" {
                let imported = PDFImportedAppearance(source: source, page: index, index: i)
                mark.importedAppearance = imported
                if has(item, "SynomancerAppearance") {
                    mark.appearance = .imported(imported)
                    mark.originalAppearance = mark.appearance
                }
            }
            mark.isHandwrittenSignature = isSignatureAnnotation(item)
            if kind == "Text", let size = try? integer(item, "SynomancerNoteSize"), (6...48).contains(size),
               let weight = PDFNoteStyle.Weight(rawValue: (try? integer(item, "SynomancerNoteStyle")) ?? 0) {
                mark.noteStyle = PDFNoteStyle(size: Double(size), weight: weight)
                mark.originalNoteStyle = mark.noteStyle
            }
            if kind == "Popup" { panels[item] = mark }
            if kind == "Popup" || kind == "Text" {
                var value: Bool = false
                mark.isOpen = resourceBoolean(item, "Open", &value) && value
                mark.originalOpen = mark.isOpen
            }
            if PDFReadingAnnotation.editableKinds.contains(kind), let panel = dict(item, "Popup") {
                owners.append((mark, item, panel))
            }
            if kind == "Squiggly" {
                mark.underlineStyle = try? PDFUnderlineStyle.read(item)
                mark.originalUnderline = mark.underlineStyle
            }
            if kind == "Link", let count = record["QuadPoints"]?.value.array?.count,
               (8...PDFLinkQuadPoints.maximumCoordinates).contains(count), count.isMultiple(of: 8),
               let coordinates = try? record.coordinates("QuadPoints", count: count) {
                mark.linkQuadRegions = PDFLinkQuadPoints(coordinates, in: Rect2D(box))?.regions
            }
            if mark.originalMarkup != nil, let array = list(item, "QuadPoints") {
                let count = resourceCount(array)
                if (8...65536).contains(count), count.isMultiple(of: 8), let values = try? numbers(array, count) {
                    mark.quadrilateralPoints = stride(from: 0, to: count, by: 2).map { offset in
                        PDFAnnotation.value(CGPoint(x: values[offset] - box.minX, y: values[offset + 1] - box.minY))
                    }
                    mark.originalPoints = mark.quadrilateralPoints
                }
            }
            mark.supportsRedraw = PDFMarkupStyle(rawValue: kind) != nil || kind == "Square" || kind == "Circle" || mark.isVertexShape
            if kind == "Stamp" {
                mark.stampName = name(item, "Name").map { "/" + $0 } ?? PDFCore.string(item, "Name")
                mark.originalStampName = mark.stampName
                var generated: Bool = false
                mark.namedStamp = resourceBoolean(item, "SynomancerNamedStamp", &generated) && generated
                mark.supportsRedraw = mark.namedStamp
                mark.loadStamp(item, on: self, at: i)
                mark.border = try? PDFBorder.read(item)
                mark.originalBorder = mark.border?.copy() as? PDFBorder
            }
            if kind == "Text" {
                let icon = PDFTextAnnotationIconType(name: name(item, "Name") ?? "Note")
                mark.iconType = icon ?? .note
                mark.originalIcon = mark.iconType
                mark.supportsRedraw = icon != nil
            }
            if kind == "Line" {
                do {
                    try mark.loadLine(item)
                    mark.needsArrowheadFillRepair = PDFAnnotation.hasStrokeOnlyClosedArrow(item)
                }
                catch is PDFUnsupported { mark.supportsRedraw = false }
            }
            if kind == "Ink" {
                do {
                    try mark.loadInk(item)
                    mark.supportsRedraw = true
                } catch is PDFUnsupported {
                    mark.supportsRedraw = false
                }
            }
            if has(item, "QuadPoints"), mark.originalPoints == nil { mark.supportsRedraw = false }
            if has(item, "CA") {
                var opacity: Double = 0
                if resourceNumber(item, "CA", &opacity), (0...1).contains(opacity) {
                    mark.originalOpacity = opacity
                } else { mark.supportsRedraw = false }
            }
            if mark.isShape || ["Ink", "Link"].contains(kind) {
                if (!mark.isShape && has(item, "IC")) || (!PDFAnnotationStroke.isClosed(kind) && has(item, "BE")) { mark.supportsRedraw = false }
                do {
                    if let border = try PDFBorder.read(item) { mark.border = border }
                } catch is PDFUnsupported {
                    mark.supportsRedraw = false
                }
                mark.originalBorder = mark.border?.copy() as? PDFBorder
            }
            if kind == "Ink", mark.supportsRedraw {
                do {
                    mark.storedPen = try PDFPenStyle.read(item, width: Double(mark.border?.lineWidth ?? 1))
                    mark.originalPen = mark.storedPen
                } catch is PDFUnsupported { mark.supportsRedraw = false }
            }
            let metadata = FieldNode(record)
            mark.contents = metadata.text("Contents")
            try mark.loadMetadata(metadata)
            mark.layerVisible = (try? layers.allows(item)) ?? false
            if mark.isShape {
                do {
                    try mark.loadShapeColors(item)
                    if kind != "Line" { try mark.readShape(item, kind: kind) }
                }
                catch is PDFUnsupported { mark.supportsRedraw = false }
            } else if PDFInkColor.supportsColor(kind) {
                let opacity = kind == "Text" ? mark.originalOpacity ?? 1 : 1
                let ink = PDFInkColor.defaultInk(kind)
                do {
                    mark.color = try PDFAnnotation.shapeColor(item, key: "C", alpha: opacity)
                        ?? PDFAnnotationColor(red: ink.r, green: ink.g, blue: ink.b, alpha: opacity)
                } catch is PDFUnsupported { mark.supportsRedraw = false }
            } else if let rgb = try? numbers(list(item, "C"), 3) {
                var alpha: Double = 1
                if kind == "Link" { resourceNumber(item, "CA", &alpha) }
                mark.color = PDFAnnotationColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: alpha)
            }
            mark.defaultStyle = metadata.text("DS", limit: 8192)
            mark.originalDefaultStyle = mark.defaultStyle
            if kind == "FreeText", let (frame, style, _) = try? StyledText.read(item) {
                mark.bounds = frame.platform
                mark.textBoxStyle = style
                if let css = mark.defaultStyle, css == (try? StyledText.DefaultStyle.automatic.resolve(style)) {
                    mark.generatedDefaultStyle = true
                }
                mark.originalBorder = mark.border?.copy() as? PDFBorder
                mark.textDirty = false
                mark.supportsRedraw = has(item, "SynomancerTextStyle")
            }
            let buttonAction = kind == "Widget" && dict(item, "A").flatMap { name($0, "S") }
                .map { ["ResetForm", "GoToR"].contains($0) } == true
            if kind == "Link" || buttonAction, let document {
                try mark.navigation.load(pageRef.document.target(record, names: &destinations),
                    named: PDFActionNamedName.read(record),
                    extra: PDFLinkAction.read(record, base: document.documentURL), in: document)
            }
            mark.defaultAppearance = metadata.text("DA", limit: 4096)
            mark.original = (i, kind, box, mark.contents, mark.color)
            if mark.opaqueStamp { mark.stampOrigin = (box, mark.color) }
            if kind == "Widget" {
                mark.readWidgetText(item, defaults: dict(.stored(pageRef.document.catalog), "AcroForm"))
            }
            if kind == "Widget", has(item, "MK") {
                do {
                    mark.widgetLook = try PDFAppearanceCharacteristics.read(require(dict(item, "MK")), control: mark.widgetControlType)
                    mark.originalLook = try WidgetAppearance(mark.widgetLook, on: mark)
                } catch {
                    mark.widgetLook = nil
                    mark.invalidLook = true
                }
            }
            result.append(mark)
        }
        if owners.contains(where: { panels[$0.2] == nil }),
           let pairs = try? AnnotationRelations.duplicatePanels(source, page: index, count: count) {
            for (i, j) in pairs {
                guard let kind = result[i].type, PDFReadingAnnotation.editableKinds.contains(kind) else { continue }
                result[i].panel = result[j]
                result[i].originalPanel = result[j]
                result[j].popupOwner = result[i]
            }
        }
        for (owner, item, entry) in owners {
            guard let panel = panels[entry], dict(entry, "Parent") == item, panel.popupOwner == nil else { continue }
            owner.panel = panel
            owner.originalPanel = panel
            panel.popupOwner = owner
        }
        return result
    }

    public var annotations: [PDFAnnotation] {
        if marks == nil {
            guard !loadingAnnotations else { return [] }
            loadingAnnotations = true
            defer { loadingAnnotations = false }
            marks = try? loadAnnotations()
        }
        return marks ?? []
    }

    /// View-owned hit target. Never insert it into the document's editable marks.
    @_spi(PDFRendering) public func temporaryLink(for range: NSRange, url: URL) -> PDFAnnotation? {
        guard document?.allowsCopying == true, PDFReadingLink.allowed(url),
              let selection = selection(for: range) else { return nil }
        let box = selection.bounds(for: self)
        guard !box.isEmpty, !box.isInfinite else { return nil }
        let link = PDFAnnotation(bounds: box, forType: .link)
        link.url = url
        link.shouldPrint = false
        link.page = self
        return link
    }

    public func annotation(at point: CGPoint) -> PDFAnnotation? {
        annotations.last { $0.hit(point) }
    }

    public func addAnnotation(_ annotation: PDFAnnotation) {
        guard annotation.attachedPage == nil, annotation.type != "Popup", editingDocument?.allowsCommenting == true else { return }
        _ = annotations
        guard marks != nil else { return }
        // A temporary detach during a snapshot or undo must keep the authored
        // object, its appearance resources, reply targets and paint order.
        if annotation.original != nil, let slot = removed.firstIndex(where: { $0.instance === annotation }) {
            let entry = removed.remove(at: slot)
            annotation.original?.index = entry.index
            restoreAnnotation(annotation)
            if let panel = annotation.popup { restoreAnnotation(panel) }
            return
        }
        annotation.attachedPage = self
        annotation.original = nil
        annotation.layerVisible = true
        marks?.append(annotation)
        if let panel = annotation.popup {
            panel.attachedPage = self
            marks?.append(panel)
        }
    }

    private func restoreAnnotation(_ annotation: PDFAnnotation) {
        annotation.attachedPage = self
        if let slot = annotation.original?.index,
           let next = marks?.firstIndex(where: { ($0.original?.index ?? Int.max) > slot }) {
            marks?.insert(annotation, at: next)
        } else {
            marks?.append(annotation)
        }
    }

    public func removeAnnotation(_ annotation: PDFAnnotation) {
        guard annotation.attachedPage === self, editingDocument?.allowsCommenting == true,
              let i = marks?.firstIndex(where: { $0 === annotation }) else { return }
        if let parent = annotation.popupOwner { parent.popup = nil; return }
        if let original = annotation.original {
            removed.append(.init(index: original.index, instance: annotation))
        }
        marks?.remove(at: i)
        if let panel = annotation.popup {
            marks?.removeAll { $0 === panel }
            panel.attachedPage = nil
        }
        annotation.attachedPage = nil
    }

    func detachAnnotations() {
        marks?.forEach { $0.attachedPage = nil }
        marks = nil
        removed.removeAll()
    }

    // Page removal prunes links before pending annotation edits are written.
    // Original indices refer to the old /Annots array, including popup entries.
    func remapAnnotations(_ indices: [Int: Int], deleting links: IndexSet) {
        func surviving(_ i: Int) -> Int? {
            links.contains(i) ? nil : i - links.count(in: 0..<i)
        }
        removed = removed.compactMap { entry in
            guard let current = surviving(entry.index) else { return nil }
            if let mark = entry.instance, mark.original != nil {
                mark.navigation.remap(indices)
                if let panel = mark.originalPanel, let slot = panel.original?.index {
                    panel.original?.index = surviving(slot) ?? slot
                }
            }
            return .init(index: current, instance: entry.instance)
        }
        marks?.removeAll { mark in
            let prior = mark.original?.index
            let current = prior.flatMap(surviving)
            if mark.type == "Link" {
                if let target = mark.destination?.page, target.document === document, indices[target.index] == nil {
                    if let current { removed.append(.init(index: current)) }
                    mark.attachedPage = nil
                    return true
                }
                if prior != nil, current == nil {
                    // A retargeted link may outlive the original destination.
                    guard mark.action != nil else { mark.attachedPage = nil; return true }
                    mark.original = nil
                }
                mark.navigation.remap(indices)
            }
            if let current { mark.original?.index = current }
            return false
        }
    }

    var protectedResetIndices: Set<Int> {
        var result = Set(removed.map(\.index))
        for mark in marks ?? [] where mark.type == "Widget" && mark.isReadOnly {
            if let index = mark.original?.index { result.insert(index) }
        }
        return result
    }

    func collect(edits: inout [PDFEdit], added: inout [PDFSnapshotAnnotation], only: PDFAnnotation? = nil,
                 before limit: Int? = nil, screenOnly: Bool = false) throws {
        // A single overlay keeps source slots stable and must not serialize unrelated drafts.
        if only == nil, !removed.isEmpty {
            // AnnotationRelations validates and removes the entire review chain
            // with its root. A separate removal of a state record is protected.
            let deleted = Set(removed.map(\.index))
            var parents: [Int: Int]?
            if removed.count > 1, let items = pageRef?.dictionary["Annots"], let count = items.value.array?.count {
                guard count <= 4096 else { throw PDFUnsupported("annotation count") }
                var indices = [ResourceDict: Int]()
                for i in 0..<count {
                    if let item = items[i] { indices[.stored(item)] = i }
                }
                parents = PDFPageRef.reviews(indices).parents
            }
            for entry in removed {
                if let root = parents?[entry.index], deleted.contains(root) { continue }
                edits.append(.init(page: index + 1, action: .remove(index: entry.index)))
            }
        }
        let candidates = (only.map { [$0] } ?? (marks ?? []).prefix(limit ?? Int.max)).filter {
            // New NoView annotations can be drawn by a separate screen layer.
            // Existing source slots still need their visibility edits applied.
            !screenOnly || $0.sourceSlot != nil || $0.shouldDisplay
        }
        for mark in candidates {
            if let original = mark.original, mark.type != original.kind,
               mark.originalMarkup == nil || mark.markupStyle == nil {
                throw PDFUnsupported("imported annotation subtype change")
            }
            guard mark.appearance != mark.originalAppearance else { continue }
            guard mark.supportsRedraw, !mark.isNewWidget, mark.popupOwner == nil,
                  mark.type != "Widget", mark.type != "Link", mark.type != "Popup" else {
                throw PDFUnsupported("annotation appearance subtype")
            }
        }
        for mark in candidates where !mark.isNewWidget && mark.popupOwner == nil {
            guard !mark.unsupportedRotation else { throw PDFUnsupported("annotation rotation") }
            var metadata = try mark.metadataChanges()
            if mark.type == "Widget" {
                let action = try mark.action?.linkAction()
                if action.map(NavigationValue.extra) != mark.navigation.original {
                    if let action {
                        guard mark.widgetControlType == .pushButtonControl else { throw PDFUnsupported("widget action") }
                        metadata.fields["A"] = try Data(action.encodedAction().utf8)
                    }
                    else { metadata.removing.insert("A") }
                }
            }
            if mark.storedPen != nil, mark.type != "Ink" { throw PDFUnsupported("pen subtype") }
            if mark.underlineStyle != nil, mark.type != "Squiggly" { throw PDFUnsupported("wave subtype") }
            let changedPoints = mark.quadrilateralPoints != mark.originalPoints
            if changedPoints, mark.quadrilateralPoints == nil || PDFMarkupStyle(rawValue: mark.type ?? "") == nil {
                throw PDFUnsupported("missing or non-markup quads")
            }
            if mark.interiorColor != nil, !mark.isShape { throw PDFUnsupported("annotation interior color") }
            if mark.changedBorder, !mark.isVertexShape, !["FreeText", "Square", "Circle", "Line", "Ink", "Link"].contains(mark.type ?? "") {
                throw PDFUnsupported("annotation border type")
            }
            if mark.type == "Link" {
                let target = try mark.navigation.value(in: require(document))
                let changed = target != mark.navigation.original
                let original = mark.original
                let recolor = original.map { mark.color != $0.color } ?? mark.assignedColor
                let comment = mark.contents != original?.contents
                let preserveBounds = original?.bounds == mark.bounds
                let metadataOnly = !changed && !comment && !recolor && !mark.changedBorder && preserveBounds
                if metadataOnly && metadata.isEmpty { continue }
                let box = Rect2D(mark.bounds).applying(try reader.geometry(index + 1).pageTransform)
                var edit: PDFEdit
                switch target {
                case .extra(let action):
                    if let original {
                        edit = PDFEdit(page: index + 1, action: .reshapeLink(index: original.index, in: box, to: nil))
                        if changed { edit.linkPatch.replacementAction = try action.encodedAction() }
                    } else {
                        edit = PDFEdit(page: index + 1, action: .actionLink(in: box, action: action))
                    }
                case .named(let name):
                    if let original {
                        edit = PDFEdit(page: index + 1, action: .reshapeLink(index: original.index, in: box, to: nil))
                        if changed { edit.linkPatch.replacementAction = try name.encodedAction() }
                    } else {
                        edit = PDFEdit(page: index + 1, action: .namedLink(in: box, name: name))
                    }
                case .link(let link, let point, let zoom):
                    if let original {
                        edit = PDFEdit(page: index + 1, action: .reshapeLink(index: original.index, in: box, to: changed ? link : nil))
                    } else {
                        edit = PDFEdit(page: index + 1, action: .link(in: box, to: link))
                    }
                    edit.landing = point.map(Point2D.init)
                    edit.zoom = zoom
                case nil:
                    guard let original, !changed else { throw PDFUnsupported("missing link target") }
                    edit = PDFEdit(page: index + 1, action: .reshapeLink(index: original.index, in: box, to: nil))
                }
                edit.linkPatch.preserveBounds = preserveBounds
                edit.linkPatch.fields = metadata.fields
                edit.metadata = metadata
                if metadataOnly { edit.metadata.mode = .only }
                if mark.changedBorder {
                    let stroke = try mark.border?.validated(allowZero: true) ?? AnnotationStroke(width: 0, dash: [])
                    edit.linkPatch.fields["BS"] = Data(try stroke.dictionary.utf8)
                }
                if comment {
                    if let text = mark.contents {
                        edit.linkPatch.fields["Contents"] = Data(try stringToken(text).utf8)
                    } else {
                        edit.linkPatch.removeContents = true
                    }
                }
                if recolor {
                    let rgba = try mark.colorComponents()
                    let rgb = try rgba.prefix(3).map(numberString).joined(separator: " ")
                    edit.linkPatch.fields["C"] = Data("[\(rgb)]".utf8)
                    edit.linkPatch.fields["CA"] = Data(try numberString(rgba[3]).utf8)
                }
                edits.append(edit)
                continue
            }
            guard mark.type == "Widget" || mark.action == nil else { throw PDFUnsupported("action on non-link annotation") }
            if let original = mark.original {
                // The imported artwork can be shared by several stamps. Rotate a
                // cloned Form or tint through its alpha mask without flattening it.
                if mark.opaqueStamp, mark.rotation != mark.sourceRotation || mark.color != original.color
                    || mark.bounds.size != original.bounds.size {
                    try mark.validate()
                    guard mark.explicitOpacity == nil, mark.stampName == mark.originalStampName,
                          mark.appearance == mark.originalAppearance, !mark.forceAppearance else {
                        throw PDFUnsupported("imported stamp appearance")
                    }
                    var edit = PDFEdit(page: index + 1, action: .comment(index: original.index, text: mark.contents ?? ""))
                    if mark.contents != original.contents, let comment = mark.contents {
                        metadata.fields["Contents"] = try Data(stringToken(comment).utf8)
                    }
                    edit.metadata = metadata
                    if mark.rotation != mark.sourceRotation || mark.bounds != original.bounds {
                        let turn = (mark.rotation - mark.sourceRotation + 360) % 360
                        edit.stampTurn = (Rect2D(mark.bounds).applying(try reader.geometry(index + 1).pageTransform), turn == 270 ? -90 : turn)
                    }
                    if mark.color != original.color {
                        guard mark.isHandwrittenSignature else {
                            throw PDFUnsupported("imported stamp tint")
                        }
                        let c = try mark.colorComponents()
                        edit.signatureTint = .init(red: c[0], green: c[1], blue: c[2])
                    }
                    edits.append(edit)
                    continue
                }
                if mark.appearance != mark.originalAppearance
                    || (mark.appearance != nil && (mark.originalMarkup != mark.markupStyle || mark.originalIcon != mark.iconType))
                    || (mark.originalMarkup == .redact && mark.markupStyle != .redact && mark.originalPoints == nil)
                    || (mark.textDirty && mark.type != "Widget") || (mark.stampDirty && !mark.opaqueStamp) || mark.forceAppearance || mark.explicitOpacity != nil
                    || (mark.type == "FreeText" && mark.supportsRedraw && mark.contents != original.contents)
                    || (mark.namedStamp && mark.stampName != mark.originalStampName)
                    || (mark.needsArrowheadFillRepair && mark.bounds.origin != original.bounds.origin)
                    || mark.vertices != mark.originalVertices || mark.shapeStyle != mark.originalShape
                    || mark.penStyle != mark.originalPen
                    || mark.underlineStyle != mark.originalUnderline
                    || changedPoints || mark.changedLine || mark.changedInk || mark.changedBorder || mark.interiorColor != mark.originalInterior
                    || mark.bounds.size != original.bounds.size || mark.color != original.color {
                    guard mark.supportsRedraw, try reader.geometry(index + 1).userBounds
                        .insetBy(dx: -0.00001, dy: -0.00001).contains(mark.bounds) else {
                        throw PDFUnsupported("unsupported annotation style or bounds")
                    }
                    var edit = PDFEdit(page: index + 1, action: .comment(index: original.index, text: mark.contents ?? ""))
                    edit.metadata = metadata
                    edit.redraw = try mark.snapshot(index + 1)
                    edits.append(edit)
                    continue
                }
                var translation: CGSize?
                if original.bounds.origin != mark.bounds.origin {
                    let transform = try reader.geometry(index + 1).userToPage
                    let dx = mark.bounds.minX - original.bounds.minX
                    let dy = mark.bounds.minY - original.bounds.minY
                    translation = CGSize(width: transform.a * dx + transform.c * dy,
                                         height: transform.b * dx + transform.d * dy)
                }
                let icon = mark.type == "Text" && mark.iconType != mark.originalIcon ? mark.iconType : nil
                let style = mark.originalMarkup == mark.markupStyle ? nil : mark.markupStyle
                if (original.contents != mark.contents && !metadata.removing.contains("Contents")) || icon != nil || style != nil {
                    var edit = PDFEdit(page: index + 1, action: .comment(index: original.index, text: mark.contents ?? ""))
                    edit.metadata = metadata
                    edit.markupStyle = style
                    edit.noteIcon = icon
                    edit.commentTranslation = translation.map(Size2D.init)
                    edits.append(edit)
                } else if let translation {
                    var edit = PDFEdit(page: index + 1, action: .move(index: original.index, by: translation))
                    edit.metadata = metadata
                    edits.append(edit)
                } else if !metadata.isEmpty {
                    var edit = PDFEdit(page: index + 1, action: .comment(index: original.index, text: ""))
                    edit.metadata = metadata
                    edit.metadata.mode = mark.type == "Widget" ? .widget : .only
                    edits.append(edit)
                }
            } else {
                added.append(try mark.snapshot(index + 1))
            }
        }
    }
}

// The raw dictionary uses slash-prefixed names and absolute PDF coordinates.
// Keep typed properties authoritative, including after in-place border edits.
extension PDFAnnotation {
    public var annotationKeyValues: [AnyHashable: Any] {
        let keys: [PDFAnnotationKey] = [.name, .subtype, .rect, .flags, .appearanceState, .contents, .textLabel, .date, .color,
            .border, .interiorColor, .open, .popup, .iconName, .quadPoints, .linePoints, .lineEndingStyles, .highlightingMode,
            .defaultAppearance, .quadding, .action, .destination, .widgetFieldType, .widgetValue,
            .widgetDefaultValue, .widgetOptions, .widgetMaxLen, .widgetAppearanceDictionary, .init(rawValue: "/DS")]
        var result = [AnyHashable: Any]()
        for key in keys { result[key.rawValue] = value(forAnnotationKey: key) }
        for key in legacyKeys.keys {
            result["/" + key] = value(forAnnotationKey: .init(rawValue: "/" + key))
        }
        return result
    }

    public func value(forAnnotationKey key: PDFAnnotationKey) -> Any? {
        switch key {
        case .name: return annotationName
        case .appearanceState: return stampState.map { "/" + $0 }
        case .subtype: return type.map { "/" + $0 }
        case .rect:
            #if os(macOS)
            return NSValue(rect: bounds)
            #else
            return NSValue(cgRect: bounds)
            #endif
        case .flags: return NSNumber(value: annotationFlags)
        case .contents: return contents
        case .textLabel: return type == "Widget" ? fieldName : userName
        case .date: return modificationDate
        case .color: return color
        case .border, .borderStyle: return border
        case .interiorColor: return interiorColor
        case .open: return type == "Text" || type == "Popup" ? NSNumber(value: isOpen) : nil
        case .popup: return popup
        case .parent: return popupOwner
        case .page: return page
        case .action: return action
        case .destination: return destination
        case .iconName: return type == "Text" ? iconType.token : stampName
        case .quadPoints:
            guard markupStyle != nil else { return nil }
            return try? markupPoints().map(Self.value)
        case .linePoints:
            guard type == "Line" else { return nil }
            return [startPoint.x + bounds.minX, startPoint.y + bounds.minY,
                    endPoint.x + bounds.minX, endPoint.y + bounds.minY].map { NSNumber(value: Double($0)) }
        case .highlightingMode: return highlightingMode as NSString?
        case .lineEndingStyles:
            return type == "Line" || type == "PolyLine" ? [startLineStyle.token, endLineStyle.token] as NSArray : nil
        case .defaultAppearance: return defaultAppearance
        case .quadding:
            guard type == "FreeText" || type == "Widget" else { return nil }
            return NSNumber(value: alignment == .right ? 2 : alignment == .center ? 1 : 0)
        case .widgetAppearanceDictionary: return widgetLook
        case .widgetFieldType: return type == "Widget" ? widgetFieldType.rawValue : nil
        case .widgetValue: return type == "Widget" ? widgetStringValue : nil
        case .widgetDefaultValue: return type == "Widget" ? widgetDefaultStringValue : nil
        case .widgetOptions: return type == "Widget" ? choices : nil
        case .widgetMaxLen: return type == "Widget" ? NSNumber(value: maximumLength) : nil
        default:
            if key.rawValue == "/DS" { return defaultStyle }
            guard key.rawValue.hasPrefix("/") else { return nil }
            let raw = String(key.rawValue.dropFirst())
            guard let value = legacyKeys[raw] else { return nil }
            if raw == "ReaddleStampText" { return value }
            return Int(value).map { NSNumber(value: $0) }
        }
    }

    @discardableResult
    public func setRect(_ value: CGRect, forAnnotationKey key: PDFAnnotationKey) -> Bool {
        guard key == .rect, !value.isEmpty, !value.isInfinite, !value.isNull,
              value.minX.isFinite, value.minY.isFinite, value.maxX.isFinite, value.maxY.isFinite else { return false }
        bounds = value
        return true
    }

    @discardableResult
    public func setBoolean(_ value: Bool, forAnnotationKey key: PDFAnnotationKey) -> Bool {
        setValue(NSNumber(value: value), forAnnotationKey: key)
    }

    @discardableResult
    public func setValue(_ value: Any, forAnnotationKey key: PDFAnnotationKey) -> Bool {
        switch key {
        #if os(macOS)
        case .subtype:
            guard type == nil, original == nil,
                  let token = (value as? PDFAnnotationSubtype)?.rawValue ?? value as? String else { return false }
            let kind = String(token.drop(while: { $0 == "/" }))
            guard !kind.isEmpty else { return false }
            type = kind
        #endif
        case .appearanceState:
            guard type == "Stamp", opaqueStamp, let current = stampState, let token = value as? String,
                  appearance == nil, let importedAppearance else { return false }
            let name = token.hasPrefix("/") ? String(token.dropFirst()) : token
            if current.utf8.elementsEqual(name.utf8) { return true }
            guard let selected = try? importedAppearance.selectingStampState(name) else { return false }
            self.importedAppearance = selected
            stampState = name
        case .action:
            guard let target = value as? PDFAction,
                  type == "Link" || (type == "Widget" && (try? target.linkAction()) != nil) else { return false }
            action = target
        case .name:
            guard type != "Popup", let id = value as? String, (1...128).contains(id.utf8.count) else { return false }
            annotationName = id
        case .rect:
            guard let rect = value as? CGRect else { return false }
            return setRect(rect, forAnnotationKey: key)
        case .flags:
            guard let n = value as? NSNumber, let flags = Int(exactly: n), (0...1_000_000).contains(flags) else { return false }
            annotationFlags = flags
        case .contents:
            guard let text = value as? String, text.utf8.count <= 65536 else { return false }
            contents = text
        case .textLabel:
            guard let text = value as? String, text.utf8.count <= 1024, type != "Link" else { return false }
            if isNewWidget { fieldName = text }
            else if type == "Widget" { return false }
            else { userName = text }
        case .date:
            guard let date = value as? Date, (-62135596800.0..<253402300800.0).contains(date.timeIntervalSince1970)
            else { return false }
            modificationDate = date
        case .color:
            guard let ink = value as? PDFAnnotationColor else { return false }
            color = ink
        case .interiorColor:
            guard isShape, let ink = value as? PDFAnnotationColor else { return false }
            interiorColor = ink
        case .border, .borderStyle:
            guard let pen = value as? PDFBorder else { return false }
            border = pen
        case .open:
            guard type == "Text" || type == "Popup", let open = value as? NSNumber else { return false }
            isOpen = open.boolValue
        case .popup:
            guard let panel = value as? PDFAnnotation else { return false }
            popup = panel
            return popup === panel
        case .iconName:
            guard let token = value as? String else { return false }
            if type == "Text", let icon = PDFTextAnnotationIconType(name: token) { iconType = icon }
            else if type == "Stamp", (1...127).contains(token.utf8.count) { stampName = token }
            else { return false }
        case .quadPoints:
            guard markupStyle != nil, let array = value as? [NSValue], (4...32768).contains(array.count),
                  array.count.isMultiple(of: 4) else { return false }
            let encoding = String(cString: Self.value(.zero).objCType)
            var result = [NSValue]()
            for entry in array {
                guard String(cString: entry.objCType) == encoding else { return false }
                #if os(macOS)
                let point = entry.pointValue
                #else
                let point = entry.cgPointValue
                #endif
                guard point.x.isFinite, point.y.isFinite else { return false }
                result.append(Self.value(CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)))
            }
            quadrilateralPoints = result
        case .linePoints:
            guard type == "Line", let n = value as? [NSNumber], n.count == 4, n.allSatisfy({ $0.doubleValue.isFinite })
            else { return false }
            startPoint = CGPoint(x: n[0].doubleValue - bounds.minX, y: n[1].doubleValue - bounds.minY)
            endPoint = CGPoint(x: n[2].doubleValue - bounds.minX, y: n[3].doubleValue - bounds.minY)
        case .highlightingMode:
            guard type == "Link" || type == "Widget",
                  let mode = (value as? PDFAnnotationHighlightingMode)?.rawValue ?? value as? String,
                  PDFAnnotationHighlightingMode.tokens.contains(mode) else { return false }
            highlightingMode = mode
        case .lineEndingStyles:
            guard type == "Line" || type == "PolyLine",
                  let names = (value as? [PDFAnnotationLineEndingStyle])?.map(\.rawValue) ?? value as? [String],
                  names.count == 2,
                  let a = PDFLineStyle(token: names[0]), let b = PDFLineStyle(token: names[1]) else { return false }
            startLineStyle = a
            endLineStyle = b
        case .quadding:
            guard type == "FreeText" || type == "Widget", let n = value as? NSNumber, let q = Int(exactly: n), (0...2).contains(q)
            else { return false }
            alignment = [.left, .center, .right][q]
        case .widgetAppearanceDictionary:
            guard type == "Widget", !invalidLook, let look = value as? PDFAppearanceCharacteristics else { return false }
            widgetLook = look
        case .defaultAppearance:
            guard type == "FreeText", let spec = value as? String else { return false }
            if spec == defaultAppearance { return true }
            guard !spec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let style = try? GeneratedAppearance.defaultStyle(spec),
                  style.size == 0 || (4...144).contains(style.size) else { return false }
            let size = style.size == 0 ? 12 : style.size
            let c = style.color
            let rgb: [Double]
            switch c.count {
            case 1: rgb = Array(repeating: c[0], count: 3)
            case 3: rgb = c
            case 4: rgb = c.prefix(3).map { 1 - min(1, $0 + c[3]) }
            default: return false
            }
            font = PDFAnnotationFont(name: style.font, size: size) ?? .systemFont(ofSize: size)
            requestedFont = style.font
            fontColor = PDFAnnotationColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
            defaultAppearance = spec
            textDirty = true
        default:
            switch key.rawValue {
            case "/DS":
                // The encoded UTF-16 string includes a two-byte BOM.
                guard type == "FreeText", let style = value as? String else { return false }
                if defaultStyle == style { return true }
                guard style.utf16.count <= 4095 else { return false }
                defaultStyle = style
            case "/ReaddleStampText":
                guard type == "Stamp", let text = value as? String, text.utf8.count <= 8192 else { return false }
                legacyKeys["ReaddleStampText"] = text
            case "/SynoSignType", "/SignType", "/ReaddleSignType", "/SynomancerSignature":
                guard type == "Stamp" || type == "Ink", let number = value as? NSNumber,
                      Int(exactly: number) == 1, key.rawValue != "/ReaddleSignType" || type == "Stamp",
                      key.rawValue != "/SynomancerSignature" || type == "Ink" else { return false }
                legacyKeys[String(key.rawValue.dropFirst())] = "1"
                isHandwrittenSignature = true
            default: return false
            }
        }
        return true
    }

    public func removeValue(forAnnotationKey key: PDFAnnotationKey) {
        switch key {
        case .highlightingMode: highlightingMode = nil
        case .lineEndingStyles: startLineStyle = .none; endLineStyle = .none
        case .action: action = nil
        case .widgetAppearanceDictionary: widgetLook = nil
        case .name: annotationName = nil
        case .contents: contents = nil
        case .date: modificationDate = nil
        case .textLabel: userName = nil
        case .popup: popup = nil
        case .interiorColor: interiorColor = nil
        case .border, .borderStyle: border = nil
        case .open: isOpen = false
        default:
            if key.rawValue == "/DS", type == "FreeText" { defaultStyle = nil }
            if key.rawValue == "/ReaddleStampText" { legacyKeys.removeValue(forKey: "ReaddleStampText") }
        }
    }
}
