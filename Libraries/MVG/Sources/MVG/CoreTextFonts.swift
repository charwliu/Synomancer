import GraphicsCoreCG
@_spi(EBook) import GraphicsCoreCT
import GraphicsCore
import struct GraphicsCore.Rect2D
import enum GraphicsCore.PathElement2D
import CoreText
import Foundation

/// An immutable font instance and its synchronized, reconstructible caches.
/// The snapshot holds only the faces actually used by the display list.
private final class FontFace: @unchecked Sendable {
    let font: CTFont
    private let lock = NSLock()
    private var paths = [CGGlyph: [PathElement2D]]()
    private var bitmapOnly = Set<CGGlyph>()
    private var conversions = 0
    var pathCount: Int { lock.withLock { conversions } }

    let metrics: FontMetrics

    init(_ font: CTFont) {
        self.font = font
        let size = CTFontGetSize(font)
        metrics = .init(unitsPerEm: Int(CTFontGetUnitsPerEm(font)),
            ascent: abs(CTFontGetAscent(font)) / size, descent: abs(CTFontGetDescent(font)) / size,
            leading: CTFontGetLeading(font) / size, capHeight: CTFontGetCapHeight(font) / size,
            xHeight: CTFontGetXHeight(font) / size)
    }

    private func checked(_ value: UInt32) throws -> CGGlyph {
        guard let glyph = CGGlyph(exactly: value), glyph != 0, glyph < CTFontGetGlyphCount(font)
        else { throw MVGError.missingGlyph }
        return glyph
    }

    func outline(_ value: UInt32) throws -> [PathElement2D]? {
        let glyph = try checked(value)
        return try lock.withLock {
            if let cached = paths[glyph] { return cached }
            if bitmapOnly.contains(glyph) { return nil }
            let scale = 1 / CTFontGetSize(font)
            var transform = CGAffineTransform(scaleX: scale, y: -scale)
            conversions += 1
            let path = CTFontCreatePathForGlyph(font, glyph, &transform)
            if path?.isEmpty != false {
                var g = glyph
                let box = CTFontGetBoundingRectsForGlyphs(font, .default, &g, nil, 1)
                if !box.isEmpty { bitmapOnly.insert(glyph); return nil }
            }
            let result = try path?.elements64 ?? []
            if paths.count >= 4096 { paths.removeAll(keepingCapacity: true) }
            paths[glyph] = result
            return result
        }
    }

    func raster(_ value: UInt32, size: Double) throws -> GlyphImage {
        guard (1...16384).contains(size) else { throw MVGError.capacityExceeded }
        var glyph = try checked(value)
        let em = CGFloat(size)
        let instance = CTFontCreateCopyWithAttributes(font, em, nil, nil)
        let box = CTFontGetBoundingRectsForGlyphs(instance, .default, &glyph, nil, 1)
        if box.isEmpty { throw MVGError.missingGlyph }
        let bounds = box.integral.insetBy(dx: -2, dy: -2)
        guard let w = Int(exactly: bounds.width), let h = Int(exactly: bounds.height),
              (1...16384).contains(w), (1...16384).contains(h), w * h <= 1 << 24,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw MVGError.capacityExceeded }
        context.setShouldSmoothFonts(false)
        context.setFillColor(gray: 1, alpha: 1)
        var origin = CGPoint(x: -bounds.minX, y: -bounds.minY)
        CTFontDrawGlyphs(instance, &glyph, &origin, 1, context)
        guard let data = context.data else { throw MVGError.capacityExceeded }
        let rect = Rect2D(x: bounds.minX / em, y: -bounds.maxY / em, width: bounds.width / em, height: bounds.height / em)
        let color = CTFontGetSymbolicTraits(instance).contains(.traitColorGlyphs)
        let bytes = withExtendedLifetime(context) {
            let pixels = UnsafeRawBufferPointer(start: data, count: w * h * 4)
            return color ? Array(pixels) : stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }
        }
        return try GlyphImage(format: color ? .premultipliedSRGBA8 : .alpha8,
                              width: w, height: h, bytes: bytes, emBounds: rect)
    }
}

private struct FrozenFonts: FontResources {
    let domain: UUID
    let faces: [FontID: FontFace]
    var fonts: Set<FontID> { Set(faces.keys) }

    func instance(_ id: FontID) throws -> FontFace {
        guard let face = faces[id] else { throw MVGError.invalidResource }
        return face
    }

    func face(_ id: FontID) throws -> GraphicsCore.FontFace {
        let m = try instance(id).metrics
        return try .init(id: id, metrics: .init(unitsPerEm: m.unitsPerEm, ascent: m.ascent,
            descent: m.descent, leading: m.leading, capHeight: m.capHeight, xHeight: m.xHeight))
    }

    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]? {
        try instance(font).outline(glyph.value)
    }

    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        try instance(font).raster(glyph.value, size: pixelsPerEm)
    }
}

private func uniqueID() -> SIMD2<UInt64> {
    withUnsafeBytes(of: UUID().uuid) { $0.loadUnaligned(as: SIMD2<UInt64>.self) }
}

public final class CoreTextFontProvider: CoreTextFontBridge, @unchecked Sendable {
    public let scope: SIMD2<UInt64>
    private let domain = UUID()
    private let lock = NSLock()
    private var faces = [FontID: FontFace]()
    private var registered = [Data: [Int: FontID]]()
    private var local = [FontID]()

    public init(scope: SIMD2<UInt64>? = nil) { self.scope = scope ?? uniqueID() }

    private func face(_ id: FontID) throws -> FontFace {
        try lock.withLock {
            guard let face = faces[id] else { throw MVGError.invalidResource }
            return face
        }
    }

    public func fontID(for actualFont: CTFont) throws -> FontID {
        guard CTFontGetSize(actualFont).isFinite, CTFontGetSize(actualFont) > 0 else { throw MVGError.invalidResource }
        return lock.withLock {
            if let id = faces.first(where: { CFEqual($0.value.font, actualFont) })?.key { return id }
            let id = FontID(scope: scope, instance: uniqueID())
            faces[id] = FontFace(actualFont)
            return id
        }
    }

    public func register(data: Data, faceIndex: Int) throws -> FontID {
        guard !data.isEmpty, faceIndex >= 0 else { throw MVGError.invalidResource }
        if let id = lock.withLock({ registered[data]?[faceIndex] }) { return id }
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
              descriptors.indices.contains(faceIndex) else { throw MVGError.invalidResource }
        let font = CTFontCreateWithFontDescriptor(descriptors[faceIndex], 12, nil)
        return lock.withLock {
            if let id = registered[data]?[faceIndex] { return id }
            let id = FontID(scope: scope, instance: uniqueID())
            registered[data, default: [:]][faceIndex] = id
            local.append(id)
            faces[id] = FontFace(font)
            return id
        }
    }

    public func resolve(_ descriptor: FontDescriptor) throws -> FontID {
        func matches(_ font: CTFont) -> Bool {
            let names = [CTFontCopyFamilyName(font), CTFontCopyPostScriptName(font), CTFontCopyFullName(font)]
            guard names.contains(where: { ($0 as String).caseInsensitiveCompare(descriptor.family) == .orderedSame })
            else { return false }
            guard let face = descriptor.face else { return true }
            let style = CTFontCopyName(font, kCTFontStyleNameKey) as String?
            return names.dropFirst().contains { ($0 as String).caseInsensitiveCompare(face) == .orderedSame }
                || style?.caseInsensitiveCompare(face) == .orderedSame
        }
        let privateFace = lock.withLock { local.first { id in faces[id].map { matches($0.font) } ?? false } }
        let base: CTFont
        if let privateFace {
            if descriptor.variations.isEmpty { return privateFace }
            base = try face(privateFace).font
        } else {
            let family = CTFontCreateWithName(descriptor.family as CFString, 12, nil)
            if matches(family) { base = family }
            else if let style = descriptor.face {
                let attributes = [kCTFontFamilyNameAttribute: descriptor.family, kCTFontStyleNameAttribute: style]
                let candidate = CTFontCreateWithFontDescriptor(CTFontDescriptorCreateWithAttributes(attributes as CFDictionary), 12, nil)
                base = matches(candidate) ? candidate : CTFontCreateWithName(style as CFString, 12, nil)
            } else { throw MVGError.invalidResource }
            guard matches(base) else { throw MVGError.invalidResource }
        }
        if descriptor.variations.isEmpty { return try fontID(for: base) }
        let axes = CTFontCopyVariationAxes(base) as? [[String: Any]] ?? []
        var values = [NSNumber: Double]()
        for (tag, value) in descriptor.variations {
            guard tag.utf8.count == 4, value.isFinite else { throw MVGError.invalidResource }
            let code = tag.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let id = NSNumber(value: code)
            guard let axis = axes.first(where: { ($0[kCTFontVariationAxisIdentifierKey as String] as? NSNumber) == id }),
                  let min = axis[kCTFontVariationAxisMinimumValueKey as String] as? Double,
                  let max = axis[kCTFontVariationAxisMaximumValueKey as String] as? Double,
                  value >= min, value <= max else { throw MVGError.invalidResource }
            values[id] = value
        }
        let attrs = [kCTFontVariationAttribute: values]
        return try fontID(for: CTFontCreateCopyWithAttributes(base, 0, nil,
            CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)))
    }

    public func metrics(for font: FontID) throws -> FontMetrics {
        try face(font).metrics
    }

    func font(_ id: FontID) throws -> CTFont { try face(id).font }
    func conversions(_ id: FontID) throws -> Int { try face(id).pathCount }
    public func outline(font: FontID, glyph: UInt32) throws -> [PathElement2D]? { try face(font).outline(glyph) }
    /// Capture the actual fallback faces after layout, without retaining the registry.
    public func snapshot(for ids: Set<FontID>) throws -> any FontResources {
        var selected = [FontID: FontFace]()
        for id in ids {
            try Task.checkCancellation()
            selected[id] = try face(id)
        }
        return FrozenFonts(domain: domain, faces: selected)
    }

    public func makeLayoutAdapter() throws -> any CoreTextLayoutAdapter { CoreTextAdapter(provider: self) }
}

// Native glyphs need the final device phase before rasterization. Keep
// the font private to this file and expose only immutable drawing inputs.
struct NativeGlyph {
    let font: CTFont
    let glyph: CGGlyph
    let bounds: Rect2D
    let color: Bool

    let scale: CGFloat

    func draw(in context: CGContext) {
        context.scaleBy(x: scale, y: -scale)
        context.setShouldSmoothFonts(false)
        context.setFillColor(gray: 1, alpha: 1)
        var g = glyph, origin = CGPoint.zero
        CTFontDrawGlyphs(font, &g, &origin, 1, context)
    }
}

extension RecordedRun {
    var supportsNativeGlyphs: Bool { lease is FrozenFonts || CoreTextFonts.hasNativeFaces(lease) }

    // Both Core Text registries issue unique, immutable FontID instances.
    // Other providers may reuse a scope across revisions, so keep them list-local.
    private static let coreTextDomain = UUID()
    var atlasDomain: UUID? {
        if let frozen = lease as? FrozenFonts { return frozen.domain }
        return CoreTextFonts.hasNativeFaces(lease) ? Self.coreTextDomain : nil
    }

    func nativeGlyph(_ key: GlyphKey) throws -> NativeGlyph {
        guard var glyph = CGGlyph(exactly: key.glyph) else { throw MVGError.invalidResource }
        let font: CTFont
        if let fonts = lease as? FrozenFonts {
            font = try fonts.instance(key.font).font
        } else if let native = try CoreTextFonts.nativeFont(key.font, in: lease) {
            font = native
        } else {
            throw MVGError.invalidResource
        }
        let scale = 1 / CTFontGetSize(font)
        // The run matrix already places vertical glyphs. Size the atlas stamp around
        // the unrotated glyph origin used by CTFontDrawGlyphs, even for vertical fonts.
        let bounds = CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, nil, 1)
        return NativeGlyph(font: font, glyph: glyph,
                           bounds: try GraphicsCG.rect(bounds.applying(CGAffineTransform(scaleX: scale, y: -scale))),
                           color: CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs), scale: scale)
    }
}
