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

    static func read(_ mk: ResourceDict, control: PDFWidgetControlType) throws -> PDFAppearanceCharacteristics {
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
    var text: WidgetTextStyle?
    var comb: Bool?
    var updateCharacteristics = true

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

    func appearances(_ item: ResourceDict, defaults: ResourceDict?, store: PDFObjectStore, button: String?,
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

    func apply(to fields: inout PDFDictionary, patch: inout [String: Data], item: ResourceDict,
               defaults: ResourceDict?, store: PDFObjectStore, fonts: inout WidgetFonts) throws {
        if let text {
            let tokens = try text.tokens(&fonts, store: store)
            patch["DA"] = Data(tokens.da.utf8)
            patch["Q"] = Data(tokens.q.utf8)
            if let custom = tokens.custom { patch["SynomancerFont"] = Data(custom.utf8) }
            else if text.resource == nil { fields.removeValue(forKey: "SynomancerFont") }
        }
        let mk = try fields["MK"].map(store.dictionary) ?? [:]
        guard ["I", "RI", "IX"].allSatisfy({ mk[$0] == nil }) else { throw PDFUnsupported("widget icon") }
        if updateCharacteristics {
            if removed { fields.removeValue(forKey: "MK") }
            else { patch["MK"] = try encoded(keeping: mk) }
        }
        let old = try fields["AP"].map(store.dictionary) ?? [:]
        let info = try WidgetInfo(item)
        if let comb {
            // Changing a shared field would also require repainting all of its siblings.
            guard info.field.type == "Tx", fields["Parent"] == nil, fields["Kids"] == nil,
                  !comb || info.flags & (4096 | 8192 | 1_048_576) == 0 else {
                throw PDFUnsupported("comb field flags")
            }
            let flags = comb ? info.flags | 16_777_216 : info.flags & ~16_777_216
            patch["Ff"] = Data(String(flags).utf8)
        }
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

/// Variable text has its own default appearance, independent of the /MK border and background.
struct WidgetTextStyle: Equatable, Sendable {
    var font: String
    var resource: String?
    var size: Double
    var color: [Double]
    var alignment: Int

    static func read(_ info: WidgetInfo, defaults: Dict?) throws -> Self {
        try read(info, defaults: defaults.map(ResourceDict.borrowed))
    }

    static func read(_ info: WidgetInfo, defaults: ResourceDict?) throws -> Self {
        let owner = info.source("DA", defaults: defaults)
        let spec = try owner.flatMap { item in
            try has(item, "DA") ? require(string(item, "DA", limit: 4096)) : nil
        }
        let parsed = try GeneratedAppearance.defaultStyle(spec ?? "", resolveAlias: false)
        let key = parsed.font.isEmpty ? "Helvetica" : parsed.font
        let binding = defaults.flatMap { dict($0, "DR") }.flatMap { dict($0, "Font") }.flatMap { dict($0, key) }
        let base = binding.flatMap { name($0, "BaseFont") }
        let requested = owner.flatMap { string($0, "SynomancerFont", limit: 128) }
        let q = info.source("Q", defaults: defaults)
        let alignment = try q.map { try has($0, "Q") ? integer($0, "Q") : 0 } ?? 0
        guard (0...2).contains(alignment) else { throw PDFUnsupported("widget alignment") }
        return Self(font: requested ?? base ?? GeneratedAppearance.standardAliases[key] ?? key, resource: parsed.font.isEmpty ? nil : key,
                    size: parsed.size, color: parsed.color, alignment: alignment)
    }

    var families: [String] { [font, "Helvetica", "PingFang SC", "SF Arabic"] }

    func tokens(_ fonts: inout WidgetFonts, store: PDFObjectStore) throws -> (da: String, q: String, custom: String?) {
        let base = WidgetFonts.standard.contains(font) ? font : "Helvetica"
        let key = try resource ?? fonts.register(base, store: store)
        guard (size == 0 || (4...144).contains(size)), font.utf8.count <= 128, !key.isEmpty,
              key.utf8.count <= 127, [1, 3, 4].contains(color.count), color.allSatisfy({ (0...1).contains($0) })
        else { throw PDFUnsupported("widget text style") }
        let values = try color.map { try numberString($0) }.joined(separator: " ")
        let op = color.count == 1 ? "g" : color.count == 3 ? "rg" : "k"
        let da = try "(\(store.buttonName(key)) \(numberString(size)) Tf \(values) \(op))"
        let custom = try resource == nil && base != font ? stringToken(font) : nil
        return (da, String(alignment), custom)
    }
}

/// Reserve distinct /DR names without modifying fonts shared by other fields.
struct WidgetFonts {
    static let standard: Set<String> = ["Helvetica", "Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique",
        "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique",
        "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic"]
    private var keys = [String: String]()
    var isEmpty: Bool { keys.isEmpty }

    mutating func register(_ base: String, store: PDFObjectStore) throws -> String {
        if let key = keys[base] { return key }
        let root = try require(store.catalogReference)
        let catalog = try require(store.object(root).dictionary)
        let form = try catalog["AcroForm"].map(store.dictionary) ?? [:]
        let dr = try form["DR"].map(store.dictionary) ?? [:]
        let fonts = try dr["Font"].map(store.dictionary) ?? [:]
        guard Self.standard.contains(base) else { throw PDFUnsupported("widget font") }
        let prefix = base == "Helvetica" ? "Helv" : base
        var key = prefix, suffix = 0
        while fonts[key] != nil || keys.values.contains(key) {
            suffix += 1
            key = prefix + String(suffix)
        }
        keys[base] = key
        return key
    }

    func install(in store: PDFObjectStore, fields: Data? = nil) throws {
        guard !isEmpty || fields != nil else { return }
        let root = try require(store.catalogReference)
        let catalog = try require(store.object(root).dictionary)
        let form = try catalog["AcroForm"].map(store.dictionary) ?? [:]
        let resources = try form["DR"].map(store.dictionary) ?? [:]
        let fonts = try resources["Font"].map(store.dictionary) ?? [:]
        var additions = [String: Data]()
        for base in keys.keys.sorted() {
            let key = try require(keys[base])
            guard fonts[key] == nil else { throw PDFUnsupported("widget font collision") }
            let ref = try store.allocate()
            try store.replace(ref, with: Data("<< /Type /Font /Subtype /Type1 /BaseFont /\(base) /Encoding /WinAnsiEncoding >>".utf8))
            additions[key] = Data(ref.token.utf8)
        }
        let bindings = try PDFObjectStore.encode(fonts, replacing: additions)
        var changes = ["DR": try PDFObjectStore.encode(resources, replacing: ["Font": bindings])]
        changes["Fields"] = fields
        let updated = try PDFObjectStore.encode(form, replacing: changes)
        try store.replace(root, with: PDFObjectStore.encode(catalog, replacing: ["AcroForm": updated]))
    }
}
