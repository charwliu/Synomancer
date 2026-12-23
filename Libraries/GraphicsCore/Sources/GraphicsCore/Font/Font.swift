public enum FontError: Error {
    case invalidResource, wrongScope, missingGlyph, invalidRun, unsupported, limitExceeded
}

public struct FontID: Hashable, Sendable {
    public let scope: SIMD2<UInt64>
    public let instance: SIMD2<UInt64>
    public init(scope: SIMD2<UInt64>, instance: SIMD2<UInt64>) {
        self.scope = scope; self.instance = instance
    }
}

public struct FontDescriptor: Sendable {
    public let families: [String]
    public let face: String?
    public let weight, width: Double
    public let variations: [String: Double]
    public init(families: [String], face: String? = nil, weight: Double = 400,
        width: Double = 1, variations: [String: Double] = [:]) throws {
        guard !families.isEmpty, families.allSatisfy({ !$0.isEmpty }), face?.isEmpty != true,
              (1...1000).contains(weight), width.isFinite, width > 0,
              variations.allSatisfy({ validTag($0.key) && $0.value.isFinite }) else {
            throw FontError.invalidResource
        }
        self.families = families
        self.face = face
        self.weight = weight
        self.width = width
        self.variations = variations
    }
}

public struct FontMetrics: Sendable {
    public let unitsPerEm: Int
    public let ascent, descent, leading: Double
    public let capHeight, xHeight: Double?
    public init(unitsPerEm: Int, ascent: Double, descent: Double, leading: Double,
        capHeight: Double?, xHeight: Double?) throws {
        guard unitsPerEm > 0, ascent >= 0, descent >= 0,
              [ascent, descent, leading, capHeight ?? 0, xHeight ?? 0].allSatisfy(\.isFinite)
        else { throw FontError.invalidResource }
        self.unitsPerEm = unitsPerEm
        self.ascent = ascent
        self.descent = descent
        self.leading = leading
        self.capHeight = capHeight
        self.xHeight = xHeight
    }
}

public struct FontFace: Sendable {
    public let id: FontID
    public let metrics: FontMetrics
    public init(id: FontID, metrics: FontMetrics) { self.id = id; self.metrics = metrics }
}

public enum GlyphImageFormat: Sendable { case alpha8, premultipliedSRGBA8 }
public struct GlyphImage: Sendable {
    public let format: GlyphImageFormat
    public let width, height: Int
    public let bytes: [UInt8]
    public let emBounds: Rect2D
    public init(format: GlyphImageFormat, width: Int, height: Int,
        bytes: [UInt8], emBounds: Rect2D) throws {
        let stride = format == .alpha8 ? 1 : 4
        guard width > 0, height > 0, emBounds.origin.x.isFinite, emBounds.origin.y.isFinite,
              emBounds.size.width.isFinite, emBounds.size.height.isFinite,
              emBounds.size.width > 0, emBounds.size.height > 0 else { throw FontError.invalidResource }
        guard width <= (64 * 1024 * 1024) / stride / height else { throw FontError.limitExceeded }
        guard bytes.count == width * stride * height else { throw FontError.invalidResource }
        self.format = format
        self.width = width
        self.height = height
        self.bytes = bytes
        self.emBounds = emBounds
    }
}

public protocol FontSnapshot: Sendable {
    var fonts: Set<FontID> { get }
    func face(_ id: FontID) throws -> FontFace
    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]?
    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage
}

public protocol FontProvider: FontFallback {
    var scope: SIMD2<UInt64> { get }
    func register(bytes: [UInt8], faceIndex: Int) throws -> FontID
    func resolve(_ request: FontRequest) throws -> FontFace
    func freeze(_ ids: Set<FontID>) throws -> any FontSnapshot
}

public struct FontFeatures: Sendable {
    public let values: [String: Int]
    public init(_ values: [String: Int]) throws {
        guard values.allSatisfy({ validTag($0.key) && $0.value >= 0 }) else {
            throw FontError.invalidResource
        }
        self.values = values
    }
}

public enum FontStyle: Sendable { case normal, italic, oblique(degrees: Double) }
public struct FontRequest: Sendable {
    public let descriptor: FontDescriptor
    public let size: Double
    public let style: FontStyle
    public let language, script: String?
    public let features: FontFeatures
    public let orientation: WritingOrientation
    public init(descriptor: FontDescriptor, size: Double, style: FontStyle, language: String?,
        script: String?, features: FontFeatures, orientation: WritingOrientation) throws {
        guard size.isFinite, size > 0, language?.isEmpty != true, script.map(validTag) != false
        else { throw FontError.invalidResource }
        if case let .oblique(degrees) = style, !degrees.isFinite { throw FontError.invalidResource }
        self.descriptor = descriptor
        self.size = size
        self.style = style
        self.language = language
        self.script = script
        self.features = features
        self.orientation = orientation
    }
}

public struct FontMatch: Sendable {
    public let range: TextRange
    public let face: FontFace
    public init(range: TextRange, face: FontFace) { self.range = range; self.face = face }
}

public protocol FontFallback: Sendable {
    func match(_ input: TextRange, request: FontRequest) throws -> [FontMatch]
}

private func validTag(_ tag: String) -> Bool {
    tag.utf8.count == 4 && tag.utf8.allSatisfy { (32...126).contains($0) }
}
