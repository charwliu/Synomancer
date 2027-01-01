import CHarfBuzz
import struct GraphicsCore.GlyphID
import Foundation
@_spi(FontTables) import GraphicsCore

/// One immutable SFNT, including the selected face of a collection.
@_spi(PDFText) public final class HBFontFile: Sendable {
    public let data: Data
    fileprivate init(_ data: Data) { self.data = data }
}

/// A collection of application-supplied OpenType fonts. It does not register system fonts.
public struct HBFonts: FontResources {
    public let scope: SIMD2<UInt64>
    private let faces: [FontID: OpenTypeFace]
    let ordered: [OpenTypeFace]

    public init(files: [URL]) throws {
        try self.init(files: files, embedded: [])
    }

    /// Embedded resources precede installed files when matching equivalent faces.
    public init(files: [URL], embedded: [Data]) throws {
        try self.init(files: files, sharedScope: nil, embedded: embedded)
    }

    /// Attach supplementary faces to a resource scope owned by a different font provider.
    @_spi(FontTables)
    public init(files: [URL], sharedScope: SIMD2<UInt64>?, embedded: [Data] = []) throws {
        let scope = sharedScope ?? SIMD2(UInt64.random(in: .min ... .max), UInt64.random(in: .min ... .max))
        self.scope = scope
        ordered = try (0..<(embedded.count + files.count)).flatMap { fileIndex in
            let resource: OpaquePointer?
            if fileIndex < embedded.count {
                let data = embedded[fileIndex]
                guard !data.isEmpty, let count = UInt32(exactly: data.count) else { throw FontError.invalidResource }
                resource = data.withUnsafeBytes {
                    hb_blob_create_or_fail($0.baseAddress?.assumingMemoryBound(to: CChar.self), count,
                                           HB_MEMORY_MODE_DUPLICATE, nil, nil)
                }
            } else {
                resource = hb_blob_create_from_file_or_fail(files[fileIndex - embedded.count].path)
            }
            guard let blob = resource else { throw FontError.invalidResource }
            defer { hb_blob_destroy(blob) }
            let count = hb_face_count(blob)
            guard count > 0 else { throw FontError.invalidResource }
            return try (0..<count).map { faceIndex in
                let instance = sharedScope == nil ? SIMD2(UInt64(fileIndex), UInt64(faceIndex))
                    : SIMD2(UInt64.random(in: .min ... .max), UInt64.random(in: .min ... .max))
                let id = FontID(scope: scope, instance: instance)
                return try OpenTypeFace(blob: blob, index: faceIndex, id: id)
            }
        }
        faces = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0) })
    }

    init(scope: SIMD2<UInt64>, ordered: [OpenTypeFace]) {
        self.scope = scope
        self.ordered = ordered
        faces = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0) })
    }

    /// Match only an exact PostScript name so a family alias cannot select a different style.
    @_spi(PDFText) public func pdfFace(postScriptName: String) -> FontID? {
        let key = postScriptName.lowercased()
        return ordered.first { $0.postScriptName == key }?.id
    }

    @_spi(PDFText) public func pdfName(_ id: FontID) throws -> String {
        let face = try lookup(id)
        return OpenTypeFace.name(in: hb_font_get_face(face.font), id: HB_OT_NAME_ID_POSTSCRIPT_NAME.rawValue,
                                 preserveCase: true) ?? face.names.first ?? "HBFont"
    }

    /// Family, full and PostScript names from the OpenType name table.
    public func names(for id: FontID) throws -> [String] { try lookup(id).names }

    /// Bind a publication's CSS family without modifying the underlying face or registering it.
    public func assigning(family: String, unicodeRange: CharacterSet?, synthesizeBold: Bool = false) -> Self {
        HBFonts(scope: scope, ordered: ordered.map {
            OpenTypeFace(base: $0, font: hb_font_reference($0.font), alias: family.lowercased(), coverage: unicodeRange,
                         synthesizeBold: synthesizeBold)
        })
    }

    public func metrics(families: [String], bold: Bool, italic: Bool) throws -> FontMetrics {
        try face(families: families, bold: bold, italic: italic).metrics
    }

    @_spi(SVGLayout) public func face(families: [String], bold: Bool, italic: Bool) throws -> FontFace {
        for family in families {
            let matches = ordered.filter { $0.names.contains(family.lowercased()) }
            func distance(_ face: OpenTypeFace) -> Double {
                abs(face.weight - (bold ? 700 : 400)) + (face.italic == italic ? 0 : 1000)
            }
            if let best = matches.min(by: { distance($0) < distance($1) }) {
                return try face(best.id)
            }
        }
        guard let first = ordered.first else { throw FontError.missingGlyph }
        return try face(first.id)
    }

    private init(base: Self, variants: [OpenTypeFace]) {
        scope = base.scope
        ordered = base.ordered
        var faces = base.faces
        for variant in variants { faces[variant.id] = variant }
        self.faces = faces
    }

    public var fonts: Set<FontID> { Set(faces.keys) }

    private func lookup(_ id: FontID) throws -> OpenTypeFace {
        guard let face = faces[id] else { throw FontError.invalidResource }
        return face
    }

    package func installedPostScriptName(_ id: FontID) -> String? {
        faces[id]?.installedName
    }

    /// Quartz needs the same glyph numbering as the face that shaped this run.
    @_spi(PDFText)
    public func fontFile(_ id: FontID) -> HBFontFile? {
        faces[id]?.fontFile()
    }

    /// Drawing needs matching outlines, unlike the invisible PDF text layer.
    @_spi(PDFText)
    public func drawingFontFile(_ id: FontID) -> HBFontFile? {
        faces[id]?.drawingFont()
    }

    /// A zero-width directional boundary for PDF readers that attach an
    /// initial nonspacing mark in visual order to the preceding Latin text.
    @_spi(PDFText)
    public static var pdfRightToLeftSource: (font: HBFontFile, glyph: UInt16)? {
        guard let fonts = try? HBSystemFonts.pdf.fonts(for: "\u{200F}", families: ["Arial", "Tahoma"]) else { return nil }
        for face in fonts.ordered {
            var glyph: hb_codepoint_t = 0
            if hb_font_get_nominal_glyph(face.font, 0x200F, &glyph) != 0,
               hb_font_get_glyph_h_advance(face.font, glyph) == 0,
               let id = UInt16(exactly: glyph), id != 0, let font = face.fontFile() {
                return (font, id)
            }
        }
        return nil
    }

    /// Resolve the logical source of a joined Arabic cluster before GSUB.
    /// Quartz cannot infer the original letters from contextual forms alone.
    @_spi(PDFText)
    public func arabicPDFGlyphs(for range: GraphicsCore.TextRange, in id: FontID)
        -> [(id: UInt16, advanceInEm: Double)]? {
        guard let face = faces[id], let span = try? range.source.convert(range, to: .utf8).bounds,
              span.count >= 2 else { return nil }
        let text = range.source.text
        let start = text.utf8.index(text.utf8.startIndex, offsetBy: span.lowerBound)
        let end = text.utf8.index(start, offsetBy: span.count)
        let scalars = text.unicodeScalars[start..<end]
        guard let first = scalars.first, first.properties.isAlphabetic,
              hb_unicode_script(hb_unicode_funcs_get_default(), first.value) == HB_SCRIPT_ARABIC else { return nil }
        var result: [(UInt16, Double)] = []
        for scalar in scalars {
            var glyph: hb_codepoint_t = 0
            guard hb_font_get_nominal_glyph(face.font, scalar.value, &glyph) != 0, let id = UInt16(exactly: glyph), id != 0 else { return nil }
            let advance = Double(hb_font_get_glyph_h_advance(face.font, glyph)) / face.scale
            result.append((id, advance))
        }
        return result
    }

    public func face(_ id: FontID) throws -> FontFace {
        let face = try lookup(id)
        var extents = hb_font_extents_t()
        guard hb_font_get_h_extents(face.font, &extents) != 0 else { throw FontError.invalidResource }
        func height(_ tag: hb_ot_metrics_tag_t) -> Double? {
            var value: hb_position_t = 0
            hb_ot_metrics_get_position_with_fallback(face.font, tag, &value)
            return value > 0 ? Double(value) / face.scale : nil
        }
        return try FontFace(id: id, metrics: FontMetrics(unitsPerEm: face.units,
            ascent: Double(extents.ascender) / face.scale, descent: -Double(extents.descender) / face.scale,
            leading: Double(extents.line_gap) / face.scale,
            capHeight: height(HB_OT_METRICS_TAG_CAP_HEIGHT), xHeight: height(HB_OT_METRICS_TAG_X_HEIGHT)),
            baselines: face.baselines)
    }

    // HarfBuzz passes the per-glyph Outline as draw_data. Only the
    // immutable dispatch table is shared between concurrent draws.
    private final class OutlineCallbacks: @unchecked Sendable {
        static let shared = OutlineCallbacks()
        let table = hb_draw_funcs_create()!

        private init() {
            let callbacks = table
            hb_draw_funcs_set_move_to_func(callbacks, { _, data, _, x, y, _ in
                let path = Outline.get(data)
                path.pointee.elements.append(.move(path.pointee.point(x, y)))
            }, nil, nil)
            hb_draw_funcs_set_line_to_func(callbacks, { _, data, _, x, y, _ in
                let path = Outline.get(data)
                path.pointee.elements.append(.line(path.pointee.point(x, y)))
            }, nil, nil)
            hb_draw_funcs_set_quadratic_to_func(callbacks, { _, data, _, cx, cy, x, y, _ in
                let path = Outline.get(data)
                path.pointee.elements.append(.quad(path.pointee.point(cx, cy), path.pointee.point(x, y)))
            }, nil, nil)
            hb_draw_funcs_set_cubic_to_func(callbacks, { _, data, _, ax, ay, bx, by, x, y, _ in
                let path = Outline.get(data)
                path.pointee.elements.append(.cubic(path.pointee.point(ax, ay), path.pointee.point(bx, by), path.pointee.point(x, y)))
            }, nil, nil)
            hb_draw_funcs_set_close_path_func(callbacks, { _, data, _, _ in
                Outline.get(data).pointee.elements.append(.close)
            }, nil, nil)
            hb_draw_funcs_make_immutable(table)
        }

        deinit { hb_draw_funcs_destroy(table) }
    }

    public func outline(_ glyph: GlyphID, in id: FontID) throws -> [PathElement2D]? {
        let face = try lookup(id)
        if hb_ot_color_has_png(hb_font_get_face(face.font)) != 0 {
            let image = hb_ot_color_glyph_reference_png(face.font, glyph.value)
            defer { hb_blob_destroy(image) }
            if hb_blob_get_length(image) > 0 || SBIXRaster.contains(face.font, glyph: glyph.value) { return nil }
            if try EmbeddedStrike.find(face.font, glyph: glyph.value, ppem: .max) != nil { return nil }
        }
        var path = Outline(scale: face.scale)
        let callbacks = OutlineCallbacks.shared.table
        // HarfBuzz calls the draw functions synchronously. Each concurrent
        // glyph owns its buffer and the pointer never escapes this call.
        withUnsafeMutablePointer(to: &path) { storage in
            hb_font_draw_glyph(face.font, glyph.value, callbacks, storage)
        }
        // Keep scalable outlines on hybrid faces. Bitmap-only glyphs have
        // no drawing operations, even when the font has an empty glyf table.
        if path.elements.isEmpty,
           try EmbeddedStrike.find(face.font, glyph: glyph.value, ppem: .max, monochrome: true) != nil { return nil }
        return path.elements
    }

    public func bitmap(_ glyph: GlyphID, in id: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        let face = try lookup(id)
        guard pixelsPerEm.isFinite, pixelsPerEm > 0, pixelsPerEm <= 16384 else {
            throw FontError.invalidResource
        }
        let ppem = UInt32(max(1, pixelsPerEm.rounded()))
        // A hybrid font can report glyf extents even for a bitmap. Use
        // the same strike for both its pixels and its placement.
        if let raster = try SBIXRaster.image(face.font, glyph: glyph.value, ppem: Int(ppem)) {
            return raster
        }
        if let strike = try EmbeddedStrike.find(face.font, glyph: glyph.value, ppem: Int(ppem)) {
            return try strike.image(face.font)
        }
        if let strike = try EmbeddedStrike.find(face.font, glyph: glyph.value, ppem: Int(ppem), monochrome: true) {
            return try strike.image(face.font)
        }
        let font = hb_font_create_sub_font(face.font)
        defer { hb_font_destroy(font) }
        hb_font_set_ppem(font, ppem, ppem)
        let blob = hb_ot_color_glyph_reference_png(font, glyph.value)
        defer { hb_blob_destroy(blob) }
        var length: UInt32 = 0
        var box = hb_glyph_extents_t()
        guard let bytes = hb_blob_get_data(blob, &length), length > 0,
              length <= 80 << 20,
              hb_font_get_glyph_extents(font, glyph.value, &box) != 0 else { throw FontError.unsupported }
        let (w, h, pixels) = try GlyphPNG.decode(Data(bytes: bytes, count: Int(length)))
        return try GlyphImage(format: .premultipliedSRGBA8, width: w, height: h, bytes: pixels,
            emBounds: Rect2D(origin: Point2D(x: Double(box.x_bearing) / face.scale, y: -Double(box.y_bearing) / face.scale),
                             size: Size2D(width: Double(box.width) / face.scale, height: -Double(box.height) / face.scale)))
    }
}

private struct Outline {
    var elements: [PathElement2D] = []
    let scale: Double
    init(scale: Double) { self.scale = scale }
    static func get(_ data: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<Outline> {
        data!.assumingMemoryBound(to: Outline.self)
    }
    func point(_ x: Float, _ y: Float) -> Point2D { Point2D(x: Double(x) / scale, y: -Double(y) / scale) }
}

final class OpenTypeFace: @unchecked Sendable {
    struct NamedStyle {
        let index: UInt32
        let postScript: String?
        let subfamily: String?
    }

    // Variations and synthetic bold change the outlines, not the glyph IDs.
    private let baseFace: OpenTypeFace?
    private let fileLock = NSLock()
    private lazy var cachedFontFile = makeFontFile()

    func drawingFont() -> HBFontFile? {
        // Family aliases retain the original hb_font_t. A different font
        // instance can have synthetic weight or custom variation coordinates.
        if let baseFace { return font == baseFace.font ? baseFace.drawingFont() : nil }
        guard axes.isEmpty else { return nil }
        return fontFile()
    }

    func fontFile() -> HBFontFile? {
        guard installedName == nil else { return nil }
        if let baseFace { return baseFace.fontFile() }
        return fileLock.withLock { cachedFontFile }
    }

    fileprivate let installedName: String?
    let font: OpaquePointer
    let id: FontID
    let units: Int
    let baselines: OpenTypeBaselines?
    let names: [String]
    let restrictedFamily: String?
    private let coverage: CharacterSet?
    private var synthesizeBold = false
    let weight: Double
    let width: Double
    let italic: Bool
    let axes: [hb_ot_var_axis_info_t]
    let namedStyles: [NamedStyle]
    var scale: Double { Double(units) }

    convenience init(blob: OpaquePointer, index: UInt32, id: FontID, localized: Bool = false) throws {
        guard let face = hb_face_create_or_fail(blob, index) else { throw FontError.invalidResource }
        defer { hb_face_destroy(face) }
        try self.init(face: face, id: id, localized: localized)
    }

    init(face: OpaquePointer, id: FontID, localized: Bool, installed: InstalledFace? = nil) throws {
        units = Int(hb_face_get_upem(face))
        guard units > 0, hb_face_get_glyph_count(face) > 0 else { throw FontError.invalidResource }
        self.id = id
        baseFace = nil
        restrictedFamily = nil
        coverage = nil
        if let installed {
            font = hb_font_reference(installed.font)!
            installedName = installed.postScript
        } else {
            font = hb_font_create(face)!
            hb_ot_font_set_funcs(font)
            installedName = nil
        }
        baselines = Self.readBaselines(in: face)
        let identifiers = [HB_OT_NAME_ID_TYPOGRAPHIC_FAMILY, HB_OT_NAME_ID_FONT_FAMILY,
                 HB_OT_NAME_ID_FULL_NAME, HB_OT_NAME_ID_POSTSCRIPT_NAME].map(\.rawValue)
        let nameIDs = installed == nil ? identifiers : Array(identifiers.prefix(2))
        var aliases = nameIDs.compactMap { Self.name(in: face, id: $0) }
        var count: UInt32 = 0
        if localized, let entries = hb_ot_name_list_names(face, &count) {
            for entry in UnsafeBufferPointer(start: entries, count: Int(count)) where nameIDs.contains(entry.name_id) {
                if let alias = Self.name(in: face, id: entry.name_id, language: entry.language),
                   !aliases.contains(alias) { aliases.append(alias) }
            }
        }
        if let installed {
            // System named instances can share the default face’s name table.
            // Only family aliases are common to all weights.
            names = installed.names + aliases.filter { !installed.names.contains($0) }
            axes = []
            namedStyles = []
            weight = installed.weight
            width = installed.width
            italic = installed.italic
            hb_font_make_immutable(font)
            return
        }
        names = aliases
        var axisCount = hb_ot_var_get_axis_count(face)
        var axes = [hb_ot_var_axis_info_t](repeating: hb_ot_var_axis_info_t(), count: Int(axisCount))
        if axisCount > 0 { _ = hb_ot_var_get_axis_infos(face, 0, &axisCount, &axes) }
        self.axes = Array(axes.prefix(Int(axisCount)))
        namedStyles = (0..<hb_ot_var_get_named_instance_count(face)).map { index in
            NamedStyle(index: index,
                postScript: Self.name(in: face, id: hb_ot_var_named_instance_get_postscript_name_id(face, index)),
                subfamily: Self.name(in: face, id: hb_ot_var_named_instance_get_subfamily_name_id(face, index)))
        }
        let declaredWeight = Double(hb_style_get_value(font, HB_STYLE_TAG_WEIGHT))
        // Readable system TTCs bypass InstalledFace. Some static members
        // report the regular weight even when their English style is bold.
        if localized, axisCount == 0, declaredWeight == 400,
           let style = Self.name(in: face, id: HB_OT_NAME_ID_TYPOGRAPHIC_SUBFAMILY.rawValue)
                ?? Self.name(in: face, id: HB_OT_NAME_ID_FONT_SUBFAMILY.rawValue) {
            weight = InstalledFace.cssWeight(fullName: style, variation: declaredWeight, trait: 0)
        } else {
            weight = declaredWeight
        }
        width = Double(hb_style_get_value(font, HB_STYLE_TAG_WIDTH)) / 100
        italic = hb_style_get_value(font, HB_STYLE_TAG_ITALIC) > 0
        hb_font_make_immutable(font)
    }

    fileprivate init(base: OpenTypeFace, font: OpaquePointer, alias: String? = nil, coverage: CharacterSet? = nil,
                     synthesizeBold: Bool = false) {
        id = FontID(scope: base.id.scope, instance: SIMD2(
            UInt64.random(in: (1 << 63) ... .max), UInt64.random(in: .min ... .max)))
        self.font = font
        installedName = base.installedName
        baseFace = base
        units = base.units
        baselines = base.baselines
        restrictedFamily = alias ?? base.restrictedFamily
        self.coverage = coverage ?? base.coverage
        self.synthesizeBold = synthesizeBold
        names = alias.map { [$0] } ?? base.names
        weight = base.weight
        width = base.width
        italic = base.italic
        axes = base.axes
        namedStyles = base.namedStyles
    }

    private static func readBaselines(in face: OpaquePointer) -> OpenTypeBaselines? {
        let table = hb_face_reference_table(face, 0x42415345) // BASE
        defer { hb_blob_destroy(table) }
        var length: UInt32 = 0
        guard let bytes = hb_blob_get_data(table, &length), length > 0 else { return nil }
        return OpenTypeBaselines(Data(bytes: bytes, count: Int(length)))
    }

    var postScriptName: String? {
        installedName?.lowercased() ?? Self.name(in: hb_font_get_face(font), id: HB_OT_NAME_ID_POSTSCRIPT_NAME.rawValue)
    }

    static func name(in face: OpaquePointer?, id: hb_ot_name_id_t, language: hb_language_t? = nil, preserveCase: Bool = false) -> String? {
        guard id != HB_OT_NAME_ID_INVALID.rawValue else { return nil }
        let locale = language ?? hb_language_from_string("en", -1)
        let length = hb_ot_name_get_utf8(face, id, locale, nil, nil)
        guard length > 0, length < 4096 else { return nil }
        var capacity = length + 1
        var bytes = [UInt8](repeating: 0, count: Int(capacity))
        bytes.withUnsafeMutableBytes {
            _ = hb_ot_name_get_utf8(face, id, locale, &capacity, $0.baseAddress?.assumingMemoryBound(to: CChar.self))
        }
        let value = String(decoding: bytes.prefix(Int(capacity)), as: UTF8.self)
        return preserveCase ? value : value.lowercased()
    }

    func closest(_ value: Double, axis tag: hb_tag_t, default defaultValue: Double) -> Double {
        guard let axis = axes.first(where: { $0.tag == tag }) else { return defaultValue }
        return min(max(value, Double(axis.min_value)), Double(axis.max_value))
    }

    func instance(for request: FontRequest, named index: UInt32?, embolden: Float) throws -> OpenTypeFace {
        // Publication aliases describe CSS faces independently of the file's internal weight.
        // Prefer the native weight axis when it can supply a bold instance.
        let expand = synthesizeBold && request.descriptor.weight >= 600 &&
            !axes.contains { $0.tag == HB_STYLE_TAG_WEIGHT.rawValue && $0.max_value >= 600 }
        guard installedName == nil, !axes.isEmpty || embolden > 0 || expand else { return self }
        var preferred: [hb_tag_t: Double] = [:]
        let face = hb_font_get_face(font)
        if let index {
            var count = UInt32(axes.count)
            var values = [Float](repeating: 0, count: axes.count)
            _ = hb_ot_var_named_instance_get_design_coords(face, index, &count, &values)
            for axis in axes where axis.axis_index < count {
                preferred[axis.tag] = Double(values[Int(axis.axis_index)])
            }
        } else {
            preferred[HB_STYLE_TAG_WEIGHT.rawValue] = request.descriptor.weight
            preferred[HB_STYLE_TAG_WIDTH.rawValue] = 100 * request.descriptor.width
            let italicTag = HB_STYLE_TAG_ITALIC.rawValue
            let slantTag = HB_STYLE_TAG_SLANT_ANGLE.rawValue
            let hasItalic = axes.contains { $0.tag == italicTag }
            let hasSlant = axes.contains { $0.tag == slantTag }
            switch request.style {
            case .normal:
                preferred[italicTag] = 0
                preferred[slantTag] = 0
            case .italic:
                preferred[italicTag] = 1
                preferred[slantTag] = hasItalic ? 0 : -14
            case .oblique(let degrees):
                preferred[italicTag] = hasSlant ? 0 : 1
                preferred[slantTag] = -degrees
            }
        }
        for (tag, value) in request.descriptor.variations {
            preferred[hb_tag_from_string(tag, -1)] = value
        }
        let coords = axes.compactMap { axis -> hb_variation_t? in
            guard let value = preferred[axis.tag] else { return nil }
            let clamped = Float(min(max(value, Double(axis.min_value)), Double(axis.max_value)))
            guard clamped != axis.default_value else { return nil }
            return hb_variation_t(tag: axis.tag, value: clamped)
        }
        guard !coords.isEmpty || embolden > 0 || expand else { return self }
        // The default subfont functions delegate to their parent and would use its axis coordinates.
        guard let instance = hb_font_create(face) else { throw FontError.limitExceeded }
        hb_ot_font_set_funcs(instance)
        hb_font_set_variations(instance, coords, UInt32(coords.count))
        if expand {
            // Grow ink and advances together by up to one CSS pixel, preserving vertical metrics.
            hb_font_set_synthetic_bold(instance, Float(min(1 / request.size, 0.08)), 0, 0)
        } else if embolden > 0 {
            // Keep the italic face's advances and kerning. Only thicken the contours.
            hb_font_set_synthetic_bold(instance, embolden, embolden, 1)
        }
        hb_font_make_immutable(instance)
        return OpenTypeFace(base: self, font: instance)
    }

    deinit { hb_font_destroy(font) }

    func covers(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            if scalar.properties.isDefaultIgnorableCodePoint { return true }
            if let coverage, !coverage.contains(scalar) { return false }
            var glyph: UInt32 = 0
            return hb_font_get_nominal_glyph(font, scalar.value, &glyph) != 0
        }
    }
}

enum CJKFallback {
    // A TC handwritten face can lack simplified characters. Match its SC
    // counterpart before falling back to an unrelated print typeface.
    static func handwrittenCompanion(_ name: String) -> String? {
        switch name {
        case "hannotate tc", "hanzipen tc": return String(name.dropLast(2)) + "sc"
        case "hannotatetc-w5", "hannotatetc-w7", "hanzipentc-w3", "hanzipentc-w5":
            return name.replacingOccurrences(of: "tc-", with: "sc-")
        default: return nil
        }
    }

    static func familySuffix(for language: String?, containsKana: @autoclosure () -> Bool) -> String {
        let parts = language?.lowercased().split(separator: "-") ?? []
        switch parts.first {
        case "ja": return "jp"
        case "ko": return "kr"
        case "und", nil:
            return parts.dropFirst().first == "jpan" || containsKana() ? "jp" : "sc"
        case "zh", "yue":
            if parts.contains("hk") || parts.contains("mo") { return "hk" }
            if parts.contains("hant") || parts.contains("tw") || parts.first == "yue" { return "tc" }
            return "sc"
        default: return "sc"
        }
    }

    static func preferredFamilies(suffix: String) -> [String] {
        let systemFamilies: [String]
        switch suffix {
        case "jp": systemFamilies = ["hiragino sans", "hiragino kaku gothic pro-n", "mplus 1p"]
        case "kr": systemFamilies = ["apple sd gothic neo"]
        case "hk": systemFamilies = ["pingfang hk", "pingfang tc"]
        case "tc": systemFamilies = ["pingfang tc"]
        default: systemFamilies = ["pingfang sc", "source han serif sc", "source han sans sc", "hiragino sans gb"]
        }
        return ["noto sans cjk " + suffix, "noto sans " + suffix,
                "noto serif cjk " + suffix, "noto serif " + suffix] + systemFamilies
    }

    static func containsKana(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            let script = hb_unicode_script(hb_unicode_funcs_get_default(), $0.value)
            return script == HB_SCRIPT_HIRAGANA || script == HB_SCRIPT_KATAKANA
        }
    }

    static func usesLocalizedFace(_ character: Character, japanese: Bool) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch hb_unicode_script(hb_unicode_funcs_get_default(), scalar.value) {
            case HB_SCRIPT_HAN, HB_SCRIPT_HIRAGANA, HB_SCRIPT_KATAKANA,
                 HB_SCRIPT_HANGUL, HB_SCRIPT_BOPOMOFO:
                return true
            default:
                // Shared Japanese punctuation has Script=Common.
                return japanese && ((0x3000...0x303F).contains(scalar.value)
                    || (0x3099...0x309C).contains(scalar.value)
                    || (0x30A0...0x30FF).contains(scalar.value)
                    || (0xFF61...0xFF9F).contains(scalar.value))
            }
        }
    }
}

extension HBFonts {
    /// Shapes a text range with the supplied faces, selecting fallback at grapheme boundaries.
    public func shape(_ input: GraphicsCore.TextRange, request: FontRequest) throws -> TextBlob {
        guard let blob = try shape(input, request: request, primaryFamilyOnly: false) else {
            throw FontError.missingGlyph
        }
        return blob
    }

    /// Shape a horizontal fragment with an explicit paragraph base or a directional override.
    /// Keep the input unchanged so clusters and carets still index the caller's source.
    @_spi(FontTables)
    public func shape(_ input: GraphicsCore.TextRange, request: FontRequest,
                      direction: HBDirection, overrideDirection: Bool) throws -> TextBlob {
        guard request.orientation == .horizontal, direction != .natural, !input.bounds.isEmpty else {
            return try shape(input, request: request)
        }
        let styled = try StyledInput(input, base: HBTextStyle(font: request), overrides: [])
        let text = try input.substring()
        let count = text.utf16.count
        guard count <= Int32.max else { throw FontError.limitExceeded }
        let order: VisualOrder
        if overrideDirection {
            // A single embedding level across scripts and fallback faces. The
            // visual indices sort segments, HarfBuzz orders glyphs within each.
            let rtl = direction == .rightToLeft
            order = VisualOrder(rightToLeft: rtl, levels: Array(repeating: direction.rawValue, count: count),
                                indices: (0..<count).map { Int32(rtl ? count - 1 - $0 : $0) })
        } else {
            order = try VisualOrder.paragraph(text, direction: direction) { try $0(0..<count) }
        }
        guard let line = try compose(input, styled: styled, order: order) else { throw FontError.missingGlyph }
        return line.blob
    }

    /// Use an em cell for upright glyphs when OpenType has no vertical metrics.
    /// Ordinary shaping and paragraph typesetting retain HarfBuzz's default.
    @_spi(FontTables)
    public func shapeWithVerticalEmFallback(_ input: GraphicsCore.TextRange, request: FontRequest) throws -> TextBlob {
        let styled = try StyledInput(input, base: HBTextStyle(font: request), overrides: [])
        guard let result = try composeRuns(input, styled: styled, primaryFamilyOnly: false, order: nil,
            paragraph: nil, expansion: [:], insets: [:], initialAdvance: 0, probe: nil, verticalEmFallback: true)?.line
        else { throw FontError.missingGlyph }
        return result.blob
    }

    /// Use the supplied primary family only when it covers the entire shaping range.
    @_spi(FontTables)
    public func shapeFromPrimaryFamily(_ input: GraphicsCore.TextRange, request: FontRequest) throws -> TextBlob? {
        guard request.descriptor.face == nil else { return nil }
        return try shape(input, request: request, primaryFamilyOnly: true)
    }

    private struct Segment {
        let face: OpenTypeFace?
        let style: HBTextStyle
        var bytes: Range<Int>
        let level: UInt8
        let visual: Int32
        var script: hb_script_t?
    }

    fileprivate struct FacePlan {
        let primary: OpenTypeFace
        let requested, localized, fallback: [OpenTypeFace]
        let named: [FontID: UInt32]
        let embolden: [FontID: Float]
        let japanese: Bool
    }

    // Scoped to a single immutable StyledInput and font collection. Keep only
    // recent spans so long chapters cannot retain a plan for every style run.
    final class ProbeCache {
        fileprivate final class Entry {
            let kana: Bool
            let plan: FacePlan
            // Cache only exact single scalars. Canonically equivalent clusters
            // need not have the same cmap coverage (e.g. é and e + acute).
            var faces: [UInt32: OpenTypeFace] = [:]

            init(kana: Bool, plan: FacePlan) {
                self.kana = kana
                self.plan = plan
            }
        }
        fileprivate var plans: [Int: Entry] = [:]
    }

    private func facePlan(for request: FontRequest, primaryFamilyOnly: Bool,
                          containsKana: Bool) throws -> FacePlan? {
        let familyNames = request.descriptor.families.map { $0.lowercased() }
        let families = primaryFamilyOnly ? familyNames.prefix(1) : familyNames[...]
        let candidates = ordered.filter { face in
            if let family = face.restrictedFamily { return families.contains(family) }
            return !primaryFamilyOnly || families.contains(where: face.names.contains)
        }
        if primaryFamilyOnly && candidates.isEmpty { return nil }
        let italic: Bool
        switch request.style {
        case .normal: italic = false
        case .italic, .oblique: italic = true
        }
        let weight = request.descriptor.weight
        let weightTag = HB_STYLE_TAG_WEIGHT.rawValue
        let canSynthesize = request.descriptor.face == nil && italic && weight >= 600
            && request.descriptor.variations["wght"] == nil
        func availableWeight(_ face: OpenTypeFace) -> Double {
            face.closest(weight, axis: weightTag, default: face.weight)
        }
        func ranked(_ faces: [OpenTypeFace]) -> [OpenTypeFace] {
            faces.sorted {
                func distance(_ face: OpenTypeFace) -> Double {
                    let width = 100 * request.descriptor.width
                    let angle: Double
                    switch request.style {
                    case .normal: angle = 0
                    case .italic: angle = -14
                    case .oblique(let degrees): angle = -degrees
                    }
                    let matchesStyle = face.italic == italic
                        || face.closest(italic ? 1 : 0, axis: HB_STYLE_TAG_ITALIC.rawValue, default: -1) == (italic ? 1 : 0)
                        || face.closest(angle, axis: HB_STYLE_TAG_SLANT_ANGLE.rawValue, default: .infinity) == angle
                    return abs(availableWeight(face) - weight)
                        + abs(face.closest(width, axis: HB_STYLE_TAG_WIDTH.rawValue, default: face.width * 100) - width)
                        + (matchesStyle ? 0 : 1000)
                }
                return distance($0) < distance($1)
            }
        }
        var named: [FontID: UInt32] = [:]
        var requested: [OpenTypeFace] = []
        var seen: Set<FontID> = []
        let fallback = ranked(candidates)
        func append(_ face: OpenTypeFace, named index: UInt32?) {
            guard seen.insert(face.id).inserted else { return }
            requested.append(face)
            named[face.id] = index
        }
        func appendExactMatches(for name: String) {
            for face in fallback {
                if let style = face.namedStyles.first(where: { $0.postScript == name }) {
                    append(face, named: style.index)
                } else if face.names.contains(name) {
                    append(face, named: nil)
                }
            }
        }
        if let name = request.descriptor.face?.lowercased() {
            appendExactMatches(for: name)
            for family in families {
                for face in fallback where face.names.contains(family) {
                    if let style = face.namedStyles.first(where: { $0.subfamily == name }) {
                        append(face, named: style.index)
                    }
                }
            }
        }
        var embolden: [FontID: Float] = [:]
        var companions: [String] = []
        for family in families {
            if canSynthesize {
                let matches = fallback.filter { $0.names.contains(family) }
                if matches.contains(where: { availableWeight($0) >= 600 }) {
                    // The best-ranked italic may not cover every grapheme.
                    // Record the adjustment for each eligible face in this family.
                    for face in matches where face.italic && !seen.contains(face.id) {
                        let baseWeight = availableWeight(face)
                        if baseWeight <= 500 {
                            embolden[face.id] = Float((weight - baseWeight) / 10_000)
                        }
                    }
                }
            }
            appendExactMatches(for: family)
            if !primaryFamilyOnly {
                if let companion = CJKFallback.handwrittenCompanion(family) {
                    companions.append(companion)
                } else if let matched = requested.first(where: { $0.names.contains(family) }),
                          let companion = matched.names.compactMap(CJKFallback.handwrittenCompanion).first {
                    companions.append(companion)
                }
            }
        }
        if let explicit = request.descriptor.face?.lowercased(),
           let companion = CJKFallback.handwrittenCompanion(explicit), !primaryFamilyOnly {
            appendExactMatches(for: companion)
        }
        for companion in companions { appendExactMatches(for: companion) }
        guard let primary = (requested.first ?? fallback.first) else { throw FontError.missingGlyph }
        let suffix = CJKFallback.familySuffix(for: request.language, containsKana: containsKana)
        let japanese = suffix == "jp"
        let localized = CJKFallback.preferredFamilies(suffix: suffix)
            .flatMap { family in fallback.filter { $0.names.contains(family) } }
        return FacePlan(primary: primary, requested: requested, localized: localized,
                        fallback: fallback, named: named, embolden: embolden, japanese: japanese)
    }

    private func select(_ text: String, style: HBTextStyle, byteStart: Int, unitStart: Int,
                        order: VisualOrder?, primaryFamilyOnly: Bool, typesetting: Bool,
                        containsKana: Bool, spanStart: Int, cache: ProbeCache?) throws -> [Segment]? {
        let request = style.font
        let plan: FacePlan
        if let entry = cache?.plans[spanStart], entry.kana == containsKana {
            plan = entry.plan
        } else {
            guard let fresh = try facePlan(for: request, primaryFamilyOnly: primaryFamilyOnly,
                                           containsKana: containsKana) else { return nil }
            if let cache {
                if cache.plans.count >= 16 { cache.plans.removeAll(keepingCapacity: true) }
                cache.plans[spanStart] = .init(kana: containsKana, plan: fresh)
            }
            plan = fresh
        }
        let entry = cache?.plans[spanStart]
        // Repeated prefixes of plain Latin prose commonly form a single run.
        // Only skip segmentation after every byte has a proven face and level.
        // HarfBuzz still shapes the complete candidate, including ligatures.
        if let entry, style.attachment == nil, let first = text.utf8.first,
           let base = entry.faces[UInt32(first)] {
            let level = order?.levels[unitStart] ?? 0
            var latin = false
            var count = 0
            for byte in text.utf8 {
                guard (32...126).contains(byte), entry.faces[UInt32(byte)] === base,
                      (order?.levels[unitStart + count] ?? 0) == level else { break }
                latin = latin || (97...122).contains(byte | 32)
                count += 1
            }
            if count == text.utf8.count {
                let face = try base.instance(for: request, named: plan.named[base.id],
                                             embolden: plan.embolden[base.id, default: 0])
                return [Segment(face: face, style: style, bytes: byteStart..<(byteStart + count),
                                level: level, visual: order?.indices[unitStart] ?? 0,
                                script: request.script == nil && latin ? HB_SCRIPT_LATIN : nil)]
            }
        }
        var segments: [Segment] = []
        var unit = unitStart
        var inherited: hb_script_t?
        var offset = byteStart
        var instances: [FontID: OpenTypeFace] = [:]
        for character in text {
            let end = offset + String(character).utf8.count
            let level = order?.levels[unit] ?? 0
            if style.attachment != nil || (typesetting && character == "\t") {
                segments.append(Segment(face: nil, style: style, bytes: offset..<end, level: level,
                                        visual: order?.indices[unit] ?? 0, script: nil))
                offset = end
                unit += character.utf16.count
                continue
            }
            let baseFace: OpenTypeFace
            let scalar = entry != nil && character.unicodeScalars.count == 1
                ? character.unicodeScalars.first?.value : nil
            if let scalar, let cached = entry?.faces[scalar] {
                baseFace = cached
            } else {
                let requestedFace = plan.requested.first { $0.covers(character) }
                if primaryFamilyOnly && requestedFace == nil { return nil }
                baseFace = requestedFace
                    ?? (CJKFallback.usesLocalizedFace(character, japanese: plan.japanese)
                        ? plan.localized.first { $0.covers(character) } : nil)
                    ?? plan.fallback.first { $0.covers(character) }
                    ?? plan.primary
                if let entry, let scalar, entry.faces.count < 256 { entry.faces[scalar] = baseFace }
            }
            let face: OpenTypeFace
            if let instance = instances[baseFace.id] {
                face = instance
            } else {
                face = try baseFace.instance(for: request, named: plan.named[baseFace.id],
                                             embolden: plan.embolden[baseFace.id, default: 0])
                instances[baseFace.id] = face
            }
            if segments.last?.level != level { inherited = nil }
            if request.script == nil, let script = character.unicodeScalars.lazy.map({
                hb_unicode_script(hb_unicode_funcs_get_default(), $0.value)
            }).first(where: { $0 != HB_SCRIPT_COMMON && $0 != HB_SCRIPT_INHERITED && $0 != HB_SCRIPT_UNKNOWN }) {
                inherited = script
            }
            if let last = segments.last, last.face === face, last.level == level,
               last.script == nil || last.script == inherited {
                segments[segments.count - 1].bytes = last.bytes.lowerBound..<end
                segments[segments.count - 1].script = inherited
            } else {
                segments.append(Segment(face: face, style: style, bytes: offset..<end, level: level,
                                        visual: order?.indices[unit] ?? 0, script: inherited))
            }
            offset = end
            unit += character.utf16.count
        }
        return segments
    }

    private func shape(_ input: GraphicsCore.TextRange, request: FontRequest,
                       primaryFamilyOnly: Bool) throws -> TextBlob? {
        let style = HBTextStyle(font: request)
        let styled = try StyledInput(input, base: style, overrides: [])
        return try compose(input, styled: styled, primaryFamilyOnly: primaryFamilyOnly).map(\.blob)
    }

    func compose(_ input: GraphicsCore.TextRange, styled: StyledInput, primaryFamilyOnly: Bool = false,
                 order: VisualOrder? = nil, paragraph: HBParagraphStyle? = nil,
                 expansion: [Int: Double] = [:], insets: [Int: HBInsets] = [:],
                 initialAdvance: Double = 0) throws -> ComposedLine? {
        try composeRuns(input, styled: styled, primaryFamilyOnly: primaryFamilyOnly, order: order,
                        paragraph: paragraph, expansion: expansion, insets: insets,
                        initialAdvance: initialAdvance, probe: nil)?.line
    }

    // A break probe still shapes the exact candidate, including contextual forms.
    // Only the winning line needs glyph storage, source mapping and caret stops.
    func probeAdvance(_ input: GraphicsCore.TextRange, styled: StyledInput, order: VisualOrder,
                      paragraph: HBParagraphStyle, cache: ProbeCache) throws -> Double {
        guard let result = try composeRuns(input, styled: styled, primaryFamilyOnly: false, order: order,
                                           paragraph: paragraph, expansion: [:], insets: [:],
                                           initialAdvance: 0, probe: cache) else { throw FontError.missingGlyph }
        return result.advance
    }

    private func composeRuns(_ input: GraphicsCore.TextRange, styled: StyledInput, primaryFamilyOnly: Bool,
                             order: VisualOrder?, paragraph: HBParagraphStyle?, expansion: [Int: Double],
                             insets: [Int: HBInsets], initialAdvance: Double,
                             probe: ProbeCache?, verticalEmFallback: Bool = false) throws -> (advance: Double, line: ComposedLine?)? {
        let request = styled.base.font
        let source = input.source
        let bounds = try source.convert(input, to: .utf8).bounds
        let text = try input.substring()
        let vertical = request.orientation != .horizontal
        let order = try order ?? (vertical || text.isEmpty ? nil :
            VisualOrder.paragraph(text, direction: .natural) { resolve in
                try resolve(0..<text.utf16.count)
            })
        let units = try source.convert(input, to: .utf16).bounds
        var segments: [Segment] = []
        let containsKana = text.contains(where: CJKFallback.containsKana)
        for span in styled.starting(at: units.lowerBound) {
            if span.range.bounds.lowerBound >= units.upperBound { break }
            let part = try source.range(span.range.bounds.clamped(to: units), in: .utf16)
            let byteStart = try source.convert(part, to: .utf8).bounds.lowerBound - bounds.lowerBound
            let content = try part.bounds == units ? text : part.substring()
            guard let items = try select(content, style: span.style, byteStart: byteStart,
                                         unitStart: part.bounds.lowerBound - units.lowerBound,
                                         order: vertical ? nil : order, primaryFamilyOnly: primaryFamilyOnly,
                                         typesetting: paragraph != nil, containsKana: containsKana,
                                         spanStart: span.range.bounds.lowerBound, cache: probe) else { return nil }
            segments += items
        }
        if !vertical { segments.sort { $0.visual < $1.visual } }

        let utf8 = Array(text.utf8)
        guard utf8.count <= Int(Int32.max) else { throw FontError.limitExceeded }
        var runs: [GlyphRun] = []
        var clusters: [GlyphCluster] = []
        var variants: [FontID: OpenTypeFace] = [:]
        var pen = Point2D(x: vertical ? 0 : initialAdvance, y: vertical ? initialAdvance : 0)
        var carets: [TextCaret] = []
        var fragments: [HBFragment] = []
        func point(_ along: Double, _ cross: Double) -> Point2D {
            vertical ? Point2D(x: cross, y: along) : Point2D(x: along, y: cross)
        }
        func inline() -> Double { vertical ? pen.y : pen.x }
        for item in segments {
            try Task.checkCancellation()
            let segment = item.bytes, style = item.style, request = style.font
            let cross = -style.baselineOffset
            let bytes = try source.range((bounds.lowerBound + segment.lowerBound)..<(bounds.lowerBound + segment.upperBound),
                                         in: .utf8)
            let span = try source.convert(bytes, to: input.unit)
            let inset = insets[span.bounds.lowerBound] ?? HBInsets()
            let startPen = inline() + inset.before, firstCaret = carets.count
            pen = point(startPen, cross)
            func fragment(_ ascent: Double, _ descent: Double, run: Int?) throws {
                let advance = inline() - startPen
                let height = ascent + descent
                guard advance.isFinite, height.isFinite, height >= 0, (cross - ascent).isFinite,
                      (cross + descent).isFinite else { throw FontError.invalidRun }
                let size = Size2D(width: vertical ? height : advance, height: vertical ? advance : height)
                let rect = Rect2D(origin: point(startPen, cross - ascent), size: size)
                func decoration(_ underline: Bool) -> Rect2D? {
                    guard let face = item.face else { return nil }
                    func metric(_ tag: hb_ot_metrics_tag_t) -> Double {
                        var value: hb_position_t = 0
                        hb_ot_metrics_get_position_with_fallback(face.font, tag, &value)
                        return Double(value) * request.size / face.scale
                    }
                    let thickness = abs(metric(underline ? HB_OT_METRICS_TAG_UNDERLINE_SIZE
                                                         : HB_OT_METRICS_TAG_STRIKEOUT_SIZE))
                    let offset = metric(underline ? HB_OT_METRICS_TAG_UNDERLINE_OFFSET
                                                  : HB_OT_METRICS_TAG_STRIKEOUT_OFFSET)
                    let center = vertical ? (underline ? request.size / 2 : 0) : -offset
                    let size = Size2D(width: vertical ? thickness : advance, height: vertical ? advance : thickness)
                    return Rect2D(origin: point(startPen, cross + center - thickness / 2), size: size)
                }
                fragments.append(HBFragment(range: span, style: style, runIndex: run, bounds: rect,
                    underlineBounds: style.underline ? decoration(true) : nil,
                    strikethroughBounds: style.strikethrough ? decoration(false) : nil,
                    caretRange: firstCaret..<carets.count))
            }
            guard let face = item.face else {
                guard let paragraph else { throw FontError.invalidRun }
                let object = style.attachment
                let advance: Double
                if let object { advance = object.advance }
                else if let interval = style.tabInterval, paragraph.tabStops.isEmpty {
                    advance = interval == 0 ? 0 : interval - startPen.truncatingRemainder(dividingBy: interval)
                } else { advance = paragraph.tabAdvance(at: startPen) }
                let rtl = !vertical && item.level % 2 == 1
                let end = point(startPen + advance, cross)
                let lo = span.bounds.lowerBound, hi = span.bounds.upperBound
                carets.append(TextCaret(point: try source.range(lo..<lo, in: input.unit),
                                        affinity: .downstream, position: rtl ? end : pen))
                carets.append(TextCaret(point: try source.range(hi..<hi, in: input.unit),
                                        affinity: .upstream, position: rtl ? pen : end))
                pen = end
                try fragment(object?.ascent ?? request.size / 2, object?.descent ?? request.size / 2, run: nil)
                continue
            }
            if faces[face.id] == nil { variants[face.id] = face }
            let rtl = !vertical && item.level % 2 == 1
            guard let buffer = hb_buffer_create() else {
                throw FontError.limitExceeded
            }
            defer { hb_buffer_destroy(buffer) }
            utf8.withUnsafeBytes {
                hb_buffer_add_utf8(buffer, $0.baseAddress?.assumingMemoryBound(to: CChar.self),
                                   Int32(utf8.count), UInt32(segment.lowerBound), Int32(segment.count))
            }
            if let language = request.language {
                hb_buffer_set_language(buffer, hb_language_from_string(language, -1))
            }
            if let script = request.script {
                hb_buffer_set_script(buffer, hb_script_from_string(script, -1))
            } else if let script = item.script {
                hb_buffer_set_script(buffer, script)
            }
            hb_buffer_set_direction(buffer, vertical ? HB_DIRECTION_TTB : (rtl ? HB_DIRECTION_RTL : HB_DIRECTION_LTR))
            hb_buffer_guess_segment_properties(buffer)
            let features = request.features.values.sorted { $0.key < $1.key }.map { tag, value in
                hb_feature_t(tag: hb_tag_from_string(tag, -1), value: UInt32(clamping: value), start: 0, end: .max)
            }
            guard graphicscore_shape_ot(face.font, buffer, features, UInt32(features.count)) != 0 else {
                throw FontError.invalidResource
            }
            var count: UInt32 = 0
            guard let info = hb_buffer_get_glyph_infos(buffer, &count),
                  let positions = hb_buffer_get_glyph_positions(buffer, nil), count > 0 else { continue }
            let scale = request.size / face.scale
            if probe != nil {
                var advance = inline()
                var origin = advance
                for i in 0..<Int(count) {
                    let position = positions[i]
                    advance += (vertical ? -Double(position.y_advance) : Double(position.x_advance)) * scale
                    if style.tracking != 0, i + 1 == Int(count) || info[i].cluster != info[i + 1].cluster {
                        advance += max(style.tracking, origin - advance)
                        origin = advance
                    }
                }
                guard advance.isFinite else { throw FontError.invalidRun }
                pen = point(advance, cross)
                continue
            }
            let useEmCell: Bool
            if vertical && verticalEmFallback {
                let table = hb_face_reference_table(hb_font_get_face(face.font), 0x766D7478) // vmtx
                useEmCell = hb_blob_get_length(table) == 0
                hb_blob_destroy(table)
            } else {
                useEmCell = false
            }
            let starts = Set((0..<Int(count)).map { Int(info[$0].cluster) }).sorted()
            let ends = Dictionary(uniqueKeysWithValues: zip(starts, starts.dropFirst() + [segment.upperBound]))
            var glyphs: [PositionedGlyph] = []
            var index = 0
            while index < Int(count) {
                let origin = pen
                let first = index
                let start = Int(info[index].cluster)
                repeat {
                    if primaryFamilyOnly && info[index].codepoint == 0 { return nil }
                    let position = positions[index]
                    let natural = -Double(position.y_advance) * scale
                    // Preserve mark placement and multi-glyph clusters. Center the ink
                    // in the replacement cell without scaling its outline.
                    let single = first == index && (index + 1 == Int(count) || info[index + 1].cluster != info[index].cluster)
                    let height = useEmCell && single && natural > 0 ? request.size : natural
                    let shift = Point2D(x: Double(position.x_offset) * scale,
                                        y: -Double(position.y_offset) * scale + (height - natural) / 2)
                    let advance = Point2D(x: Double(position.x_advance) * scale, y: height)
                    glyphs.append(PositionedGlyph(id: GlyphID(info[index].codepoint), position: Point2D(x: pen.x + shift.x, y: pen.y + shift.y), advance: advance))
                    pen = Point2D(x: pen.x + advance.x, y: pen.y + advance.y)
                    index += 1
                } while index < Int(count) && Int(info[index].cluster) == start
                guard let end = ends[start] else { throw FontError.invalidRun }
                let range = try source.range((bounds.lowerBound + start)..<(bounds.lowerBound + end), in: .utf8)
                let span = try source.convert(range, to: input.unit)
                let extra = style.tracking + (expansion[span.bounds.lowerBound] ?? 0)
                if extra != 0 {
                    let last = glyphs[index - 1]
                    let delta = max(extra, (vertical ? origin.y : origin.x) - inline())
                    let advance = point((vertical ? last.advance.y : last.advance.x) + delta,
                                        vertical ? last.advance.x : last.advance.y)
                    glyphs[index - 1] = PositionedGlyph(id: last.id, position: last.position, advance: advance)
                    pen = point(inline() + delta, cross)
                }
                try carets.appendStops(for: span, from: origin, to: pen,
                                       direction: hb_buffer_get_direction(buffer), font: face.font,
                                       glyph: index == first + 1 ? glyphs[first] : nil, scale: scale)
                clusters.append(GlyphCluster(source: span,
                                             runIndex: runs.count, glyphRange: first..<index))
            }
            if paragraph != nil {
                if vertical {
                    try fragment(request.size / 2, request.size / 2, run: runs.count)
                } else {
                    var metrics = hb_font_extents_t()
                    guard hb_font_get_h_extents(face.font, &metrics) != 0 else { throw FontError.invalidResource }
                    try fragment(Double(metrics.ascender) * scale, -Double(metrics.descender) * scale, run: runs.count)
                }
            }
            pen = point(inline() + inset.after, cross)
            runs.append(try GlyphRun(font: face.id, fontSize: request.size, glyphs: glyphs,
                orientation: request.orientation, runToUser: Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)))
        }
        if probe != nil { return (inline(), nil) }
        let resources = variants.isEmpty ? self : Self(base: self, variants: Array(variants.values))
        let mapping = try TextMapping(runs: runs, coverage: input, clusters: clusters, carets: carets)
        let line = try ComposedLine(blob: TextBlob(mapping: mapping, fonts: resources),
                                    fragments: fragments, advance: inline())
        return (line.advance, line)
    }
}

private extension Array where Element == TextCaret {
    mutating func appendStops(for span: GraphicsCore.TextRange, from start: Point2D, to end: Point2D,
                              direction: hb_direction_t, font: OpaquePointer, glyph: PositionedGlyph?,
                              scale: Double) throws {
        let source = span.source
        let parts = try source.graphemes(overlapping: span)
        let rtl = direction == HB_DIRECTION_RTL
        var edges = [(span.bounds.lowerBound, rtl ? end : start)]
        // Only expose internal stops if GDEF supplies an unambiguous coordinate
        // for every internal grapheme boundary. Otherwise keep the cluster atomic.
        if parts.count > 1, let glyph {
            var count = UInt32(parts.count - 1)
            var offsets = [hb_position_t](repeating: 0, count: Int(count))
            let total = hb_ot_layout_get_ligature_carets(font, direction, glyph.id.value, 0, &count, &offsets)
            if total == offsets.count, count == total {
                let vertical = direction == HB_DIRECTION_TTB
                let positions = offsets.map {
                    vertical ? glyph.position.y - Double($0) * scale : glyph.position.x + Double($0) * scale
                }.sorted(by: rtl ? (>) : (<))
                for (part, value) in zip(parts, positions) {
                    let point = vertical ? Point2D(x: start.x, y: value) : Point2D(x: value, y: start.y)
                    edges.append((part.bounds.upperBound, point))
                }
            }
        }
        edges.append((span.bounds.upperBound, rtl ? start : end))
        for (a, b) in zip(edges, edges.dropFirst()) {
            for (edge, affinity) in [(a, TextAffinity.downstream), (b, .upstream)] {
                let point = try source.range(edge.0..<edge.0, in: span.unit)
                guard try source.caret(at: point, affinity: affinity) == point else { continue }
                append(TextCaret(point: point, affinity: affinity, position: edge.1))
            }
        }
    }
}

private extension OpenTypeFace {
    private func makeFontFile() -> HBFontFile? {
        let face = hb_font_get_face(font)
        let cmap = searchCMap()
        if cmap == nil, let blob = hb_face_reference_blob(face) {
            defer { hb_blob_destroy(blob) }
            if hb_face_count(blob) == 1 { return Self.fontFile(from: blob) }
        }
        // Rebuild just the selected member of a collection. Opening the whole
        // collection directly would silently use the first face for embedded TTCs.
        guard let builder = hb_face_builder_create() else { return nil }
        defer { hb_face_destroy(builder) }
        var count = hb_face_get_table_tags(face, 0, nil, nil)
        var tags = [hb_tag_t](repeating: 0, count: Int(count))
        hb_face_get_table_tags(face, 0, &count, &tags)
        for tag in tags {
            let table: OpaquePointer?
            if tag == 0x636d6170, let cmap {
                table = cmap.withUnsafeBytes { buffer in
                    hb_blob_create_or_fail(buffer.baseAddress?.assumingMemoryBound(to: CChar.self),
                                           UInt32(buffer.count), HB_MEMORY_MODE_DUPLICATE, nil, nil)
                }
            } else {
                table = hb_face_reference_table(face, tag)
            }
            guard let table else { return nil }
            defer { hb_blob_destroy(table) }
            guard hb_face_builder_add_table(builder, tag, table) != 0 else { return nil }
        }
        guard let blob = hb_face_reference_blob(builder) else { return nil }
        defer { hb_blob_destroy(blob) }
        return Self.fontFile(from: blob)
    }

    private static func fontFile(from blob: OpaquePointer) -> HBFontFile? {
        var length: UInt32 = 0
        guard let bytes = hb_blob_get_data(blob, &length), length > 0 else { return nil }
        return HBFontFile(Data(bytes: bytes, count: Int(length)))
    }

    /// Quartz reverses the cmap when emitting PDF text. Some CJK fonts map
    /// both Kangxi radicals and unified ideographs to the same glyph. Prefer
    /// the ordinary character over its lower-numbered radical alias.
    private func searchCMap() -> [UInt32]? {
        var glyph: UInt32 = 0
        guard (0x2f00...0x2fd5).contains(where: { hb_font_get_nominal_glyph(font, $0, &glyph) != 0 }),
              let codes = hb_set_create() else { return nil }
        defer { hb_set_destroy(codes) }
        hb_face_collect_unicodes(hb_font_get_face(font), codes)
        var removedAlias = false
        var code = UInt32.max
        var groups: [UInt32] = []
        while hb_set_next(codes, &code) != 0 {
            guard hb_font_get_nominal_glyph(font, code, &glyph) != 0 else { continue }
            if (0x2f00...0x2fd5).contains(code), let scalar = Unicode.Scalar(code),
               let unified = String(scalar).precomposedStringWithCompatibilityMapping.unicodeScalars.first {
                var other: UInt32 = 0
                if hb_font_get_nominal_glyph(font, unified.value, &other) != 0, other == glyph {
                    removedAlias = true
                    continue
                }
            }
            let n = groups.count
            if n > 0, groups[n - 2] + 1 == code, groups[n - 1] + (code - groups[n - 3]) == glyph {
                groups[n - 2] = code
            } else {
                groups += [code, code, glyph]
            }
        }
        guard removedAlias else { return nil }
        // Windows full Unicode cmap, format 12, with sequential glyph groups.
        let header: [UInt32] = [1, 0x0003000a, 12, 0x000c0000, UInt32(16 + groups.count * 4), 0, UInt32(groups.count / 3)]
        return (header + groups).map { $0.bigEndian }
    }
}

extension HBFonts {
    /// Only use the CFF interpreter's extents. Other tables can take
    /// precedence over the outline in HarfBuzz's extents dispatch.
    @_spi(PDFText) public func pdfCFFBounds(in id: FontID) -> (@Sendable (GlyphID) -> Rect2D?)? {
        guard let face = faces[id], let sfnt = hb_font_get_face(face.font) else { return nil }
        func hasTable(_ tag: UInt32) -> Bool {
            let table = hb_face_reference_table(sfnt, tag)
            defer { hb_blob_destroy(table) }
            return hb_blob_get_length(table) != 0
        }
        // Reject mixed glyf, CFF2, VARC, bitmap and color faces.
        guard hasTable(0x43464620), !hasTable(0x676C7966), !hasTable(0x43464632),
              !hasTable(0x56415243), !hasTable(0x73626978), !hasTable(0x43424454),
              !hasTable(0x45424454), !hasTable(0x434F4C52), !hasTable(0x53564720) else { return nil }
        return { glyph in
            var box = hb_glyph_extents_t()
            guard hb_font_get_glyph_extents(face.font, glyph.value, &box) != 0,
                  box.width > 0, box.height < 0,
                  ![box.width, box.height, box.x_bearing, box.y_bearing].contains(where: { $0 == .min || $0 == .max })
            else { return nil }
            // Allow for integer quantization of both bearings and dimensions.
            let scale = face.scale
            return Rect2D(origin: Point2D(x: (Double(box.x_bearing) - 2) / scale,
                                          y: (-Double(box.y_bearing) - 2) / scale),
                          size: Size2D(width: (Double(box.width) + 4) / scale,
                                       height: (4 - Double(box.height)) / scale))
        }
    }

    /// Create a drawing-only instance. PDF advances remain owned by the content stream.
    @_spi(PDFText) public func darkenedPDFOutlines(strength: Float) throws -> HBFonts {
        guard ordered.count == 1, let base = ordered.first, strength > 0, strength <= 0.05,
              let instance = hb_font_create(hb_font_get_face(base.font)) else { throw FontError.invalidResource }
        hb_ot_font_set_funcs(instance)
        hb_font_set_synthetic_bold(instance, strength, strength, 1)
        hb_font_make_immutable(instance)
        return HBFonts(scope: scope, ordered: [OpenTypeFace(base: base, font: instance)])
    }
}
