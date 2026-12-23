import CoreText
import Foundation

extension CGPath {
    var elements64: Path64 {
        var result = Path64()
        applyWithBlock { element in
            let e = element.pointee
            func p(_ i: Int) -> Point64 { .init(e.points[i].x, e.points[i].y) }
            switch e.type {
            case .moveToPoint: result.append(.move(p(0)))
            case .addLineToPoint: result.append(.line(p(0)))
            case .addQuadCurveToPoint: result.append(.quad(p(0), p(1)))
            case .addCurveToPoint: result.append(.cubic(p(0), p(1), p(2)))
            case .closeSubpath: result.append(.close)
            @unknown default: break
            }
        }
        return result
    }
}

/// An immutable font instance and its synchronized, reconstructible caches.
/// The snapshot holds only the faces actually used by the display list.
private final class FontFace: @unchecked Sendable {
    let font: CTFont
    private let lock = NSLock()
    private var paths = [CGGlyph: Path64]()
    private var bitmapOnly = Set<CGGlyph>()
    private var conversions = 0
    var pathCount: Int { lock.withLock { conversions } }

    init(_ font: CTFont) { self.font = font }

    private func checked(_ value: UInt32) throws -> CGGlyph {
        guard let glyph = CGGlyph(exactly: value), glyph != 0, glyph < CTFontGetGlyphCount(font)
        else { throw MVGError.missingGlyph }
        return glyph
    }

    func outline(_ value: UInt32) throws -> Path64? {
        let glyph = try checked(value)
        return lock.withLock {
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
            let result = path?.elements64 ?? []
            if paths.count >= 4096 { paths.removeAll(keepingCapacity: true) }
            paths[glyph] = result
            return result
        }
    }

    func raster(_ value: UInt32, size: Int) throws -> (CGImage, CGRect, Bool)? {
        guard (1...16384).contains(size) else { throw MVGError.capacityExceeded }
        var glyph = try checked(value)
        let em = CGFloat(size)
        let instance = CTFontCreateCopyWithAttributes(font, em, nil, nil)
        let box = CTFontGetBoundingRectsForGlyphs(instance, .default, &glyph, nil, 1)
        if box.isEmpty { return nil }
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
        guard let image = context.makeImage() else { throw MVGError.capacityExceeded }
        let rect = CGRect(x: bounds.minX / em, y: -bounds.maxY / em, width: bounds.width / em, height: bounds.height / em)
        return (image, rect, CTFontGetSymbolicTraits(instance).contains(.traitColorGlyphs))
    }
}

private struct BitmapRequest: Hashable {
    let font: FontID
    let glyph: UInt32
    let size: Int
}

private final class BitmapStore: @unchecked Sendable {
    private let lock = NSLock()
    private var byKey = [BitmapRequest: GlyphBitmap]()
    private var byID = [ImageID: BitmapRequest]()
    private let images = NSCache<NSUUID, CGImage>()

    init() { images.totalCostLimit = 8 << 20 }

    func bitmap(_ key: BitmapRequest, face: FontFace) throws -> GlyphBitmap? {
        try lock.withLock {
            if let bitmap = byKey[key] { return bitmap }
            guard let (image, rect, color) = try face.raster(key.glyph, size: key.size) else { return nil }
            let id = ImageID(value: UUID())
            let bitmap = GlyphBitmap(image: id, boundsInEm: rect, isColor: color)
            byKey[key] = bitmap
            byID[id] = key
            images.setObject(image, forKey: id.value as NSUUID, cost: image.bytesPerRow * image.height)
            return bitmap
        }
    }

    func image(_ id: ImageID, lookup: (FontID) throws -> FontFace) throws -> CGImage {
        try lock.withLock {
            guard let key = byID[id] else { throw MVGError.invalidResource }
            if let image = images.object(forKey: id.value as NSUUID) { return image }
            guard let (image, _, _) = try lookup(key.font).raster(key.glyph, size: key.size)
            else { throw MVGError.missingGlyph }
            images.setObject(image, forKey: id.value as NSUUID, cost: image.bytesPerRow * image.height)
            return image
        }
    }
}

private struct FrozenFonts: MVGResourceSnapshot {
    let scopeID: UUID
    let references: MVGResourceUse
    let faces: [FontID: FontFace]
    let store = BitmapStore()
    func face(_ id: FontID) throws -> FontFace {
        guard let face = faces[id] else { throw MVGError.invalidResource }
        return face
    }
    func outline(font: FontID, glyph: UInt32) throws -> Path64? { try face(font).outline(glyph) }
    func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap? {
        try store.bitmap(.init(font: font, glyph: glyph, size: pixelsPerEm), face: face(font))
    }
    func image(_ id: ImageID) throws -> CGImage { try store.image(id, lookup: face) }
    func mask(_ id: MaskID) throws -> DisplayList { throw MVGError.invalidResource }
}

public final class CoreTextFontProvider: CoreTextFontBridge, MVGResourceFreezing, @unchecked Sendable {
    public let scopeID = UUID()
    private let lock = NSLock()
    private let store = BitmapStore()
    private var faces = [FontID: FontFace]()
    private var registered = [Data: [Int: FontID]]()
    private var local = [FontID]()

    public init() {}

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
            let id = FontID(value: UUID())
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
            let id = FontID(value: UUID())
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
        let ct = try face(font).font
        let size = CTFontGetSize(ct)
        return .init(unitsPerEm: Int(CTFontGetUnitsPerEm(ct)), ascent: abs(CTFontGetAscent(ct)) / size,
                     descent: abs(CTFontGetDescent(ct)) / size, leading: CTFontGetLeading(ct) / size,
                     capHeight: CTFontGetCapHeight(ct) / size, xHeight: CTFontGetXHeight(ct) / size)
    }

    func font(_ id: FontID) throws -> CTFont { try face(id).font }
    func conversions(_ id: FontID) throws -> Int { try face(id).pathCount }
    public func outline(font: FontID, glyph: UInt32) throws -> Path64? { try face(font).outline(glyph) }
    public func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap? {
        try store.bitmap(.init(font: font, glyph: glyph, size: pixelsPerEm), face: face(font))
    }
    public func image(_ id: ImageID) throws -> CGImage { try store.image(id, lookup: face) }
    public func mask(_ id: MaskID) throws -> DisplayList { throw MVGError.invalidResource }

    public func freeze(_ use: MVGResourceUse) throws -> any MVGResourceSnapshot {
        guard use.images.isEmpty, use.masks.isEmpty else { throw MVGError.invalidResource }
        var snapshot = [FontID: FontFace]()
        for id in use.fonts { snapshot[id] = try face(id) }
        return FrozenFonts(scopeID: scopeID, references: use, faces: snapshot)
    }

    public func makeLayoutAdapter() throws -> any CoreTextLayoutAdapter { CoreTextAdapter(provider: self) }
}

// Native glyphs need the final device phase before rasterization. Keep
// the font private to this file and expose only immutable drawing inputs.
struct NativeGlyph {
    let font: CTFont
    let glyph: CGGlyph
    let bounds: CGRect
    let color: Bool

    func draw(in context: CGContext) {
        let scale = 1 / CTFontGetSize(font)
        context.scaleBy(x: scale, y: -scale)
        context.setShouldSmoothFonts(false)
        context.setFillColor(gray: 1, alpha: 1)
        var g = glyph, origin = CGPoint.zero
        CTFontDrawGlyphs(font, &g, &origin, 1, context)
    }
}

extension PagePlan {
    var supportsNativeGlyphs: Bool { recording.resources is FrozenFonts }

    // Only the built-in bridge guarantees immutable font and bitmap
    // identities across recordings. An external scope can span revisions.
    var atlasDomain: UUID { (recording.resources as? FrozenFonts)?.scopeID ?? id }

    func nativeGlyph(_ key: GlyphKey) throws -> NativeGlyph {
        guard let fonts = recording.resources as? FrozenFonts,
              var glyph = CGGlyph(exactly: key.glyph) else { throw MVGError.invalidResource }
        let font = try fonts.face(key.font).font
        let scale = 1 / CTFontGetSize(font)
        let bounds = CTFontGetBoundingRectsForGlyphs(font, .default, &glyph, nil, 1)
        return NativeGlyph(font: font, glyph: glyph,
                           bounds: bounds.applying(CGAffineTransform(scaleX: scale, y: -scale)),
                           color: CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs))
    }
}
