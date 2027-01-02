import CHarfBuzz
#if AppleFontAccess
import CoreText
#endif
import Foundation
import GraphicsCore

#if AppleFontAccess
/// Stable names for explicit PDF authoring with the platform's SF Pro face.
@_spi(PDFText) public enum HBSystemFontWeight: String, CaseIterable, Sendable {
    case regular = "Regular"
    case ultraLight = "Ultra Light"
    case thin = "Thin"
    case light = "Light"
    case medium = "Medium"
    case semibold = "Semibold"
    case bold = "Bold"
    case heavy = "Heavy"
    case black = "Black"

    public var fontName: String { "SF Pro " + rawValue }

    public init?(fontName: String) {
        guard fontName.hasPrefix("SF Pro ") else { return nil }
        self.init(rawValue: String(fontName.dropFirst("SF Pro ".count)))
    }

    public var coreTextWeight: CGFloat {
        switch self {
        case .regular: 0
        case .ultraLight: -0.8
        case .thin: -0.6
        case .light: -0.4
        case .medium: 0.23
        case .semibold: 0.3
        case .bold: 0.4
        case .heavy: 0.56
        case .black: 0.62
        }
    }

    public func coreTextFont(size: CGFloat) -> CTFont? {
        guard let base = CTFontCreateUIFontForLanguage(.system, size, nil) else { return nil }
        let attributes = [kCTFontTraitsAttribute as String: [kCTFontWeightTrait as String: coreTextWeight]]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return CTFontCreateCopyWithAttributes(base, size, nil, descriptor)
    }
}
#endif

/// One exact system instance. Core Text provides font access only, including
/// outlines for fonts without public glyf/CFF tables. HarfBuzz owns shaping.
final class InstalledFace {
    let font: OpaquePointer
    let names: [String]
    let postScript: String
    let weight: Double
    let width: Double
    let italic: Bool

    #if AppleFontAccess
    // On iPad the first enumeration can omit Heiti, and the first lookup
    // can return PingFang. Retry once by full name, never by family alone.
    private static let heiti = [
        "STHeitiSC-Light": "Heiti SC Light", "STHeitiSC-Medium": "Heiti SC Medium",
        "STHeitiTC-Light": "Heiti TC Light", "STHeitiTC-Medium": "Heiti TC Medium"
    ]

    // Retain file-backed OT instances when available. Apple CJK named faces
    // need their system metrics and outlines even when a base file is visible.
    static func supplement(_ faces: inout [OpenTypeFace], scope: SIMD2<UInt64>) {
        let existing = Set(faces.compactMap(\.postScriptName))
        let available = CTFontManagerCopyAvailablePostScriptNames() as? [String] ?? []
        var replacements = Set<String>()
        var added: [OpenTypeFace] = []
        for (offset, name) in Set(available).union(heiti.keys).sorted().enumerated() {
            let key = name.lowercased()
            guard !key.hasPrefix("."), !key.contains("lastresort") else { continue }
            if existing.contains(key), heiti[name] == nil,
               !["pingfang", "stkaiti", "hannotate", "hanzipen", "stlibian"].contains(where: key.hasPrefix) {
                continue
            }
            let id = FontID(scope: scope, instance: SIMD2(UInt64.max, UInt64(offset)))
            guard let native = InstalledFace(name),
                  let face = try? OpenTypeFace(face: hb_font_get_face(native.font), id: id,
                                               localized: true, installed: native) else { continue }
            added.append(face)
            if existing.contains(key) { replacements.insert(key) }
        }
        if !replacements.isEmpty { faces.removeAll { replacements.contains($0.postScriptName ?? "") } }
        faces += added
    }

    convenience init?(_ name: String, lookup: (String) -> CTFont = { CTFontCreateWithName($0 as CFString, 32, nil) }) {
        let fullName = Self.heiti[name]
        var next: String? = name
        while let key = next {
            next = key == name ? fullName : nil
            let ct = lookup(key)
            guard CTFontCopyPostScriptName(ct) as String == name,
                  let native = graphicscore_installed_font(Unmanaged.passUnretained(ct).toOpaque()) else { continue }
            // Heiti is static. Variable families can share a default name table.
            guard hb_font_is_immutable(native) == 0,
                  fullName == nil || OpenTypeFace.name(in: hb_font_get_face(native),
                      id: HB_OT_NAME_ID_POSTSCRIPT_NAME.rawValue) == name.lowercased() else {
                hb_font_destroy(native)
                continue
            }
            self.init(ct, native: native, name: name)
            return
        }
        return nil
    }

    convenience init?(system weight: HBSystemFontWeight) {
        guard let ct = weight.coreTextFont(size: 32),
              let native = graphicscore_installed_font(Unmanaged.passUnretained(ct).toOpaque()) else { return nil }
        guard hb_font_is_immutable(native) == 0 else {
            hb_font_destroy(native)
            return nil
        }
        self.init(ct, native: native, name: CTFontCopyPostScriptName(ct) as String)
    }

    private init(_ ct: CTFont, native: OpaquePointer, name: String) {
        font = native
        postScript = name
        let family = CTFontCopyFamilyName(ct) as String
        let full = CTFontCopyFullName(ct) as String
        var aliases = [family.lowercased(), full.lowercased(), postScript.lowercased()]
        if let english = Self.heiti[name]?.lowercased() {
            let familyName = english.split(separator: " ").dropLast().joined(separator: " ")
            for alias in [familyName, english] where !aliases.contains(alias) { aliases.append(alias) }
        }
        names = aliases
        let traits = CTFontCopyTraits(ct) as NSDictionary
        italic = CTFontGetSymbolicTraits(ct).contains(.traitItalic)
        width = max(0.1, 1 + ((traits[kCTFontWidthTrait] as? NSNumber)?.doubleValue ?? 0))
        let variable = Double(hb_style_get_value(native, HB_STYLE_TAG_WEIGHT))
        let trait = (traits[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0
        weight = Self.cssWeight(fullName: Self.heiti[name] ?? full, variation: variable, trait: trait)
    }

    #else
    private init?() { return nil }
    #endif

    deinit { hb_font_destroy(font) }

    // Some downloaded families report OS/2 weight 400 even for Bold/Black.
    // Their full names distinguish the styles even when the PS suffix is W5.
    static func cssWeight(fullName: String, variation: Double, trait: Double) -> Double {
        let style = fullName.lowercased().replacingOccurrences(of: " ", with: "")
        for (suffix, value) in [("ultralight", 100), ("thin", 200), ("light", 300),
                                ("regular", 400), ("medium", 500), ("semibold", 600),
                                ("extrabold", 800), ("bold", 700), ("black", 900)] {
            if style.hasSuffix(suffix) { return Double(value) }
        }
        if variation != 400 && (1...1000).contains(variation) { return variation }
        return trait >= 0.56 ? 900 : trait >= 0.35 ? 700 : trait <= -0.3 ? 300 : 400
    }
}
