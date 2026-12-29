import CoreGraphics
import Foundation
import PDFObjectStore

public struct PDFAppearanceCharacteristicsKey: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let backgroundColor = Self(rawValue: "BG")
    public static let borderColor = Self(rawValue: "BC")
    public static let rotation = Self(rawValue: "R")
    public static let caption = Self(rawValue: "CA")
    public static let rolloverCaption = Self(rawValue: "RC")
    public static let downCaption = Self(rawValue: "AC")
}

/// Mutable /MK object. The key-value API retains this instance so edits made
/// through a previously retrieved reference are included when saving.
public final class PDFAppearanceCharacteristics: NSObject, NSCopying {
    public var controlType = PDFWidgetControlType.unknownControl
    public var backgroundColor: PDFAnnotationColor?
    public var borderColor: PDFAnnotationColor?
    public var rotation = 0
    public var caption: String?
    public var rolloverCaption: String?
    public var downCaption: String?

    public var appearanceCharacteristicsKeyValues: [AnyHashable: Any] {
        var values: [AnyHashable: Any] = ["R": NSNumber(value: rotation)]
        values["BG"] = backgroundColor
        values["BC"] = borderColor
        values["CA"] = caption
        values["RC"] = rolloverCaption
        values["AC"] = downCaption
        return values
    }

    public func copy(with zone: NSZone? = nil) -> Any {
        let result = PDFAppearanceCharacteristics()
        result.controlType = controlType
        result.backgroundColor = backgroundColor
        result.borderColor = borderColor
        result.rotation = rotation
        result.caption = caption
        result.rolloverCaption = rolloverCaption
        result.downCaption = downCaption
        return result
    }

    static func read(_ mk: Dict, control: PDFWidgetControlType) throws -> PDFAppearanceCharacteristics {
        let result = PDFAppearanceCharacteristics()
        result.controlType = control
        result.rotation = try has(mk, "R") ? integer(mk, "R") : 0
        result.backgroundColor = try PDFAnnotation.shapeColor(mk, key: "BG", alpha: 1)
        result.borderColor = try PDFAnnotation.shapeColor(mk, key: "BC", alpha: 1)
        func caption(_ key: String) throws -> String? {
            try has(mk, key) ? require(string(mk, key, limit: 8192)) : nil
        }
        result.caption = try caption("CA")
        result.rolloverCaption = try caption("RC")
        result.downCaption = try caption("AC")
        return result
    }
}

// Value snapshot for the editing transaction. Never retain platform colors
// in PDFEdit or share a mutable appearance dictionary between widgets.
struct WidgetAppearance: Sendable, Equatable {
    let rotation: Int
    let background: [Double]
    let border: [Double]
    let caption: String?
    let rollover: String?
    let down: String?
    let removed: Bool

    init(_ value: PDFAppearanceCharacteristics?, on mark: PDFAnnotation) throws {
        func color(_ input: PDFAnnotationColor?) throws -> [Double] {
            guard let input else { return [] }
            let components = try mark.colorComponents(input)
            guard components.last == 1, components.allSatisfy({ (0...1).contains($0) }) else {
                throw PDFUnsupported("widget appearance color")
            }
            return components.prefix(3).map(Double.init)
        }
        removed = value == nil
        rotation = value?.rotation ?? 0
        background = try color(value?.backgroundColor)
        border = try color(value?.borderColor)
        caption = value?.caption
        rollover = value?.rolloverCaption
        down = value?.downCaption
        guard rotation.isMultiple(of: 90),
              [caption, rollover, down].compactMap({ $0 }).allSatisfy({ $0.utf8.count <= 8192 && !$0.contains("\0") })
        else { throw PDFUnsupported("widget appearance characteristics") }
    }

    func encoded(keeping original: PDFDictionary = [:]) throws -> Data {
        let kept = original.filter { !["R", "BG", "BC", "CA", "RC", "AC"].contains($0.key) }
        var fields = ["R": Data(String(rotation).utf8)]
        for (key, components) in [("BG", background), ("BC", border)] where !components.isEmpty {
            fields[key] = try Data(("[" + components.map { try numberString(CGFloat($0)) }.joined(separator: " ") + "]").utf8)
        }
        for (key, text) in [("CA", caption), ("RC", rollover), ("AC", down)] {
            if let text { fields[key] = try Data(stringToken(text).utf8) }
        }
        return try PDFObjectStore.encode(kept, replacing: fields)
    }

    func appearances(_ item: Dict, defaults: Dict?, store: PDFObjectStore, button: String?,
                     keeping original: PDFDictionary = [:]) throws -> Data {
        func form(_ caption: String? = nil, checked: Bool? = nil) throws -> String {
            try GeneratedAppearance(item, replacement: caption, checked: checked, defaults: defaults,
                                    widgetAppearance: self).write(to: store).token
        }
        var fields = [String: Data]()
        if let button {
            guard !button.isEmpty, button != "Off", button.utf8.count <= 127 else {
                throw PDFUnsupported("widget export state")
            }
            let off = try form(checked: false)
            let on = try form(checked: true)
            fields["N"] = Data("<< /Off \(off) \(store.buttonName(button)) \(on) >>".utf8)
        } else {
            fields["N"] = try Data(form().utf8)
        }
        var kept = original
        if try WidgetInfo(item).flags & 65536 != 0 {
            for (key, text) in [("R", rollover), ("D", down)] {
                if let text { fields[key] = try Data(form(text).utf8) }
                else { kept.removeValue(forKey: key) }
            }
        }
        return try PDFObjectStore.encode(kept, replacing: fields)
    }

    func apply(to fields: inout PDFDictionary, patch: inout [String: Data], item: Dict,
               defaults: Dict?, store: PDFObjectStore) throws {
        let mk = try fields["MK"].map(store.dictionary) ?? [:]
        guard ["I", "RI", "IX"].allSatisfy({ mk[$0] == nil }) else { throw PDFUnsupported("widget icon") }
        if removed { fields.removeValue(forKey: "MK") }
        else { patch["MK"] = try encoded(keeping: mk) }
        let old = try fields["AP"].map(store.dictionary) ?? [:]
        let info = try WidgetInfo(item)
        var button: String?
        if info.field.isCheckbox || info.field.isRadioButton {
            if let normal = old["N"] {
                let states = try store.dictionary(normal)
                guard states.count == 2, states["Off"] != nil else { throw PDFUnsupported("widget states") }
                button = try require(states.keys.first { $0 != "Off" })
            } else if info.field.isRadioButton {
                throw PDFUnsupported("missing radio export state")
            } else {
                button = info.field.value.flatMap { $0 == "Off" ? nil : $0 } ?? "Yes"
            }
        }
        patch["AP"] = try appearances(item, defaults: defaults, store: store, button: button, keeping: old)
    }
}
