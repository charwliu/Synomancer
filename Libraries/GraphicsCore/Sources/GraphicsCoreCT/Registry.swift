import CoreText
import Foundation
import GraphicsCore

private func token() -> SIMD2<UInt64> {
    SIMD2(.random(in: .min ... .max), .random(in: .min ... .max))
}

// Only the registry owns mutable lookup tables. CTFont instances are immutable;
// native matching and shaping take place outside the registry lock.
final class Registry: CoreTextFontRegistry, @unchecked Sendable {
    let scope = token()
    private let lock = NSLock()
    private var faces = [FontID: NativeFace]()
    private var ids = [CTFont: FontID]()
    private var registrations = [Data: [Int: FontID]]()
    private var local = [CTFont]()

    func makeExtractor() -> any CoreTextGlyphExtractor { Extractor(registry: self) }

    private func insert(_ face: NativeFace) -> FontID {
        if let id = ids[face.font] { return id }
        let id = FontID(scope: scope, instance: token())
        faces[id] = face
        ids[face.font] = id
        return id
    }

    func identify(_ actualFont: CTFont) throws -> FontID {
        if let existing = lock.withLock({ ids[actualFont] }) { return existing }
        let face = try NativeFace(actualFont)
        return lock.withLock { insert(face) }
    }

    func register(bytes: [UInt8], faceIndex: Int) throws -> FontID {
        try Task.checkCancellation()
        guard !bytes.isEmpty, faceIndex >= 0 else { throw FontError.invalidResource }
        let data = Data(bytes)
        if let id = lock.withLock({ registrations[data]?[faceIndex] }) { return id }
        // Data descriptors do not register the font with the application or OS.
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
              descriptors.indices.contains(faceIndex) else { throw FontError.invalidResource }
        let face = try NativeFace(CTFontCreateWithFontDescriptor(descriptors[faceIndex], 12, nil))
        try Task.checkCancellation()
        return lock.withLock {
            if let id = registrations[data]?[faceIndex] { return id }
            let id = insert(face)
            registrations[data, default: [:]][faceIndex] = id
            local.append(face.font)
            return id
        }
    }

    func freeze(_ ids: Set<FontID>) throws -> any FontSnapshot {
        try Task.checkCancellation()
        let selected = try lock.withLock {
            var selected = [FontID: NativeFace]()
            for id in ids {
                guard id.scope == scope else { throw FontError.wrongScope }
                guard let native = faces[id] else { throw FontError.invalidResource }
                selected[id] = native
            }
            return selected
        }
        return FrozenFonts(scope: scope, faces: selected)
    }

    func resolve(_ request: FontRequest) throws -> FontFace {
        let font = try font(for: request)
        let id = try identify(font)
        return try freeze([id]).face(id)
    }

    func font(for request: FontRequest) throws -> CTFont {
        try Task.checkCancellation()
        let embedded = lock.withLock { local }
        let selection = Selection(request: request)
        var candidates = [CTFont]()
        for family in request.descriptor.families {
            if let font = selection.choose(family, from: embedded) {
                candidates.append(font)
            }
        }
        guard let first = candidates.first else { throw FontError.invalidResource }
        var attributes = [CFString: Any]()
        if candidates.count > 1 {
            attributes[kCTFontCascadeListAttribute] = candidates.dropFirst().map(CTFontCopyFontDescriptor)
        }
        if !request.features.values.isEmpty {
            attributes[kCTFontFeatureSettingsAttribute] = request.features.values.map {
                [kCTFontOpenTypeFeatureTag: $0.key, kCTFontOpenTypeFeatureValue: $0.value] as [CFString: Any]
            }
        }
        if !request.descriptor.variations.isEmpty {
            let axes = CTFontCopyVariationAxes(first) as? [[CFString: Any]] ?? []
            var settings = [NSNumber: Double]()
            for (tag, value) in request.descriptor.variations {
                let id = NSNumber(value: tag.utf8.reduce(UInt32.zero) { ($0 << 8) | UInt32($1) })
                guard let axis = axes.first(where: { $0[kCTFontVariationAxisIdentifierKey] as? NSNumber == id }),
                      let low = axis[kCTFontVariationAxisMinimumValueKey] as? Double,
                      let high = axis[kCTFontVariationAxisMaximumValueKey] as? Double,
                      low <= value, value <= high else { throw FontError.invalidResource }
                settings[id] = value
            }
            attributes[kCTFontVariationAttribute] = settings
        }
        var matrix = CTFontGetMatrix(first)
        if case .oblique(let degrees) = request.style {
            guard abs(degrees) < 90 else { throw FontError.invalidResource }
            matrix.c = tan(degrees * .pi / 180)
        }
        let descriptor = attributes.isEmpty ? nil : CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        return CTFontCreateCopyWithAttributes(first, request.size, &matrix, descriptor)
    }
}

private struct Selection {
    let request: FontRequest

    var traits: [CFString: Double] {
        let weight = request.descriptor.weight
        let italic: Bool
        if case .italic = request.style { italic = true } else { italic = false }
        return [kCTFontWeightTrait: (weight - 400) / (weight < 400 ? 500 : 750),
                kCTFontWidthTrait: min(1, request.descriptor.width - 1),
                kCTFontSlantTrait: italic ? 0.2 : 0]
    }

    func choose(_ family: String, from embedded: [CTFont]) -> CTFont? {
        func matches(_ font: CTFont) -> Bool {
            let names = [CTFontCopyFamilyName(font), CTFontCopyPostScriptName(font),
                         CTFontCopyFullName(font)].map { $0 as String }
            guard names.contains(where: { $0.caseInsensitiveCompare(family) == .orderedSame }) else { return false }
            guard let face = request.descriptor.face else { return true }
            let style = CTFontCopyName(font, kCTFontStyleNameKey) as String?
            return style?.caseInsensitiveCompare(face) == .orderedSame ||
                names.dropFirst().contains { $0.caseInsensitiveCompare(face) == .orderedSame }
        }
        let desired = traits
        func distance(_ font: CTFont) -> Double {
            let actual = CTFontCopyTraits(font) as NSDictionary
            return desired.reduce(0) { $0 + abs((actual[$1.key] as? Double ?? 0) - $1.value) }
        }
        if let local = embedded.filter(matches).min(by: { distance($0) < distance($1) }) { return local }
        var attrs: [CFString: Any] = [kCTFontFamilyNameAttribute: family, kCTFontTraitsAttribute: desired]
        if let face = request.descriptor.face { attrs[kCTFontStyleNameAttribute] = face }
        let descriptor = CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)
        let candidate = CTFontCreateWithFontDescriptor(descriptor, request.size, nil)
        if matches(candidate) { return candidate }
        let named = CTFontCreateWithName((request.descriptor.face ?? family) as CFString, request.size, nil)
        return matches(named) ? named : nil
    }
}
