import CHarfBuzz
import CoreGraphics
import Foundation
@_spi(FontTables) import GraphicsCore
import ImageIO

/// A collection of application-supplied OpenType fonts. It does not register system fonts.
public struct HarfBuzzFonts: FontResources {
    public let scope: SIMD2<UInt64>
    private let faces: [FontID: OpenTypeFace]
    private let ordered: [OpenTypeFace]

    public init(files: [URL]) throws {
        try self.init(files: files, sharedScope: nil)
    }

    /// Attach supplementary faces to a resource scope owned by a different font provider.
    @_spi(FontTables)
    public init(files: [URL], sharedScope: SIMD2<UInt64>?) throws {
        let scope = sharedScope ?? SIMD2(UInt64.random(in: .min ... .max), UInt64.random(in: .min ... .max))
        self.scope = scope
        ordered = try files.enumerated().flatMap { fileIndex, file in
            guard let blob = hb_blob_create_from_file_or_fail(file.path) else {
                throw FontError.invalidResource
            }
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

    public func outline(_ glyph: GlyphID, in id: FontID) throws -> [PathElement2D]? {
        let face = try lookup(id)
        if hb_ot_color_has_png(hb_font_get_face(face.font)) != 0 {
            let image = hb_ot_color_glyph_reference_png(face.font, glyph.value)
            defer { hb_blob_destroy(image) }
            if hb_blob_get_length(image) > 0 { return nil }
        }
        let path = Outline(scale: face.scale)
        let callbacks = hb_draw_funcs_create()!
        defer { hb_draw_funcs_destroy(callbacks) }
        hb_draw_funcs_set_move_to_func(callbacks, { _, data, _, x, y, _ in
            let path = Outline.get(data)
            path.elements.append(.move(path.point(x, y)))
        }, nil, nil)
        hb_draw_funcs_set_line_to_func(callbacks, { _, data, _, x, y, _ in
            let path = Outline.get(data)
            path.elements.append(.line(path.point(x, y)))
        }, nil, nil)
        hb_draw_funcs_set_quadratic_to_func(callbacks, { _, data, _, cx, cy, x, y, _ in
            let path = Outline.get(data)
            path.elements.append(.quad(path.point(cx, cy), path.point(x, y)))
        }, nil, nil)
        hb_draw_funcs_set_cubic_to_func(callbacks, { _, data, _, ax, ay, bx, by, x, y, _ in
            let path = Outline.get(data)
            path.elements.append(.cubic(path.point(ax, ay), path.point(bx, by), path.point(x, y)))
        }, nil, nil)
        hb_draw_funcs_set_close_path_func(callbacks, { _, data, _, _ in
            Outline.get(data).elements.append(.close)
        }, nil, nil)
        hb_font_draw_glyph(face.font, glyph.value, callbacks, Unmanaged.passUnretained(path).toOpaque())
        return path.elements
    }

    public func bitmap(_ glyph: GlyphID, in id: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        let face = try lookup(id)
        guard pixelsPerEm.isFinite, pixelsPerEm > 0, pixelsPerEm <= 16384 else {
            throw FontError.invalidResource
        }
        let font = hb_font_create_sub_font(face.font)
        defer { hb_font_destroy(font) }
        let ppem = UInt32(max(1, pixelsPerEm.rounded()))
        hb_font_set_ppem(font, ppem, ppem)
        let blob = hb_ot_color_glyph_reference_png(font, glyph.value)
        defer { hb_blob_destroy(blob) }
        var length: UInt32 = 0
        var box = hb_glyph_extents_t()
        guard let bytes = hb_blob_get_data(blob, &length), length > 0,
              hb_font_get_glyph_extents(font, glyph.value, &box) != 0,
              let source = CGImageSourceCreateWithData(Data(bytes: bytes, count: Int(length)) as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?,
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 16384, h <= 16384, w <= (16 << 20) / h,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw FontError.unsupported }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw FontError.invalidResource }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return try GlyphImage(format: .premultipliedSRGBA8, width: w, height: h, bytes: pixels,
            emBounds: Rect2D(origin: Point2D(x: Double(box.x_bearing) / face.scale, y: -Double(box.y_bearing) / face.scale),
                             size: Size2D(width: Double(box.width) / face.scale, height: -Double(box.height) / face.scale)))
    }
}

private final class Outline {
    var elements: [PathElement2D] = []
    let scale: Double
    init(scale: Double) { self.scale = scale }
    static func get(_ data: UnsafeMutableRawPointer?) -> Outline {
        Unmanaged<Outline>.fromOpaque(data!).takeUnretainedValue()
    }
    func point(_ x: Float, _ y: Float) -> Point2D { Point2D(x: Double(x) / scale, y: -Double(y) / scale) }
}

private final class OpenTypeFace: @unchecked Sendable {
    struct NamedStyle {
        let index: UInt32
        let postScript: String?
        let subfamily: String?
    }

    let font: OpaquePointer
    let id: FontID
    let units: Int
    let baselines: OpenTypeBaselines?
    let names: [String]
    let weight: Double
    let width: Double
    let italic: Bool
    let axes: [hb_ot_var_axis_info_t]
    let namedStyles: [NamedStyle]
    var scale: Double { Double(units) }

    init(blob: OpaquePointer, index: UInt32, id: FontID) throws {
        guard let face = hb_face_create_or_fail(blob, index) else { throw FontError.invalidResource }
        defer { hb_face_destroy(face) }
        units = Int(hb_face_get_upem(face))
        guard units > 0, hb_face_get_glyph_count(face) > 0 else { throw FontError.invalidResource }
        self.id = id
        font = hb_font_create(face)!
        hb_ot_font_set_funcs(font)
        baselines = Self.readBaselines(in: face)
        names = [HB_OT_NAME_ID_TYPOGRAPHIC_FAMILY, HB_OT_NAME_ID_FONT_FAMILY,
                 HB_OT_NAME_ID_FULL_NAME, HB_OT_NAME_ID_POSTSCRIPT_NAME].compactMap {
            Self.name(in: face, id: $0.rawValue)
        }
        var axisCount = hb_ot_var_get_axis_count(face)
        var axes = [hb_ot_var_axis_info_t](repeating: hb_ot_var_axis_info_t(), count: Int(axisCount))
        if axisCount > 0 { _ = hb_ot_var_get_axis_infos(face, 0, &axisCount, &axes) }
        self.axes = Array(axes.prefix(Int(axisCount)))
        namedStyles = (0..<hb_ot_var_get_named_instance_count(face)).map { index in
            NamedStyle(index: index,
                postScript: Self.name(in: face, id: hb_ot_var_named_instance_get_postscript_name_id(face, index)),
                subfamily: Self.name(in: face, id: hb_ot_var_named_instance_get_subfamily_name_id(face, index)))
        }
        weight = Double(hb_style_get_value(font, HB_STYLE_TAG_WEIGHT))
        width = Double(hb_style_get_value(font, HB_STYLE_TAG_WIDTH)) / 100
        italic = hb_style_get_value(font, HB_STYLE_TAG_ITALIC) > 0
        hb_font_make_immutable(font)
    }

    private init(base: OpenTypeFace, font: OpaquePointer) {
        id = FontID(scope: base.id.scope, instance: SIMD2(
            UInt64.random(in: (1 << 63) ... .max), UInt64.random(in: .min ... .max)))
        self.font = font
        units = base.units
        baselines = base.baselines
        names = base.names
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

    private static func name(in face: OpaquePointer?, id: hb_ot_name_id_t) -> String? {
        guard id != HB_OT_NAME_ID_INVALID.rawValue else { return nil }
        let english = hb_language_from_string("en", -1)
        let length = hb_ot_name_get_utf8(face, id, english, nil, nil)
        guard length > 0, length < 4096 else { return nil }
        var capacity = length + 1
        var bytes = [UInt8](repeating: 0, count: Int(capacity))
        bytes.withUnsafeMutableBytes {
            _ = hb_ot_name_get_utf8(face, id, english, &capacity, $0.baseAddress?.assumingMemoryBound(to: CChar.self))
        }
        return String(decoding: bytes.prefix(Int(capacity)), as: UTF8.self).lowercased()
    }

    func closest(_ value: Double, axis tag: hb_tag_t, default defaultValue: Double) -> Double {
        guard let axis = axes.first(where: { $0.tag == tag }) else { return defaultValue }
        return min(max(value, Double(axis.min_value)), Double(axis.max_value))
    }

    func instance(for request: FontRequest, named index: UInt32?, embolden: Float) throws -> OpenTypeFace {
        guard !axes.isEmpty || embolden > 0 else { return self }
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
        guard !coords.isEmpty || embolden > 0 else { return self }
        // The default subfont functions delegate to their parent and would use its axis coordinates.
        guard let instance = hb_font_create(face) else { throw FontError.limitExceeded }
        hb_ot_font_set_funcs(instance)
        hb_font_set_variations(instance, coords, UInt32(coords.count))
        if embolden > 0 {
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
            var glyph: UInt32 = 0
            return hb_font_get_nominal_glyph(font, scalar.value, &glyph) != 0
        }
    }
}

private enum CJKFallback {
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
        default: systemFamilies = ["pingfang sc", "hiragino sans gb"]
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

extension HarfBuzzFonts {
    /// Shapes a text range with the supplied faces, selecting fallback at grapheme boundaries.
    public func shape(_ input: GraphicsCore.TextRange, request: FontRequest) throws -> TextBlob {
        guard let blob = try shape(input, request: request, primaryFamilyOnly: false) else {
            throw FontError.missingGlyph
        }
        return blob
    }

    /// Use the supplied primary family only when it covers the entire shaping range.
    @_spi(FontTables)
    public func shapeFromPrimaryFamily(_ input: GraphicsCore.TextRange, request: FontRequest) throws -> TextBlob? {
        guard request.descriptor.face == nil else { return nil }
        return try shape(input, request: request, primaryFamilyOnly: true)
    }

    private func shape(_ input: GraphicsCore.TextRange, request: FontRequest, primaryFamilyOnly: Bool) throws -> TextBlob? {
        let familyNames = request.descriptor.families.map { $0.lowercased() }
        let families = primaryFamilyOnly ? familyNames.prefix(1) : familyNames[...]
        let candidates = primaryFamilyOnly
            ? ordered.filter { face in families.contains(where: face.names.contains) }
            : ordered
        if primaryFamilyOnly && candidates.isEmpty { return nil }
        let source = input.source
        let bounds = try source.convert(input, to: .utf8).bounds
        let text = String(decoding: Array(source.text.utf8).dropFirst(bounds.lowerBound).prefix(bounds.count), as: UTF8.self)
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
        }
        guard let primary = (requested.first ?? fallback.first) else { throw FontError.missingGlyph }
        let suffix = CJKFallback.familySuffix(for: request.language, containsKana: text.contains(where: CJKFallback.containsKana))
        let japanese = suffix == "jp"
        let localized = CJKFallback.preferredFamilies(suffix: suffix)
            .flatMap { family in fallback.filter { $0.names.contains(family) } }
        var segments: [(OpenTypeFace, Range<Int>)] = []
        var offset = 0
        for character in text {
            let end = offset + String(character).utf8.count
            let requestedFace = requested.first { $0.covers(character) }
            if primaryFamilyOnly && requestedFace == nil { return nil }
            let face = requestedFace
                ?? (CJKFallback.usesLocalizedFace(character, japanese: japanese)
                    ? localized.first { $0.covers(character) } : nil)
                ?? fallback.first { $0.covers(character) }
                ?? primary
            if let last = segments.last, last.0 === face {
                segments[segments.count - 1].1 = last.1.lowerBound..<end
            } else {
                segments.append((face, offset..<end))
            }
            offset = end
        }

        let utf8 = Array(text.utf8)
        guard utf8.count <= Int(Int32.max) else { throw FontError.limitExceeded }
        var runs: [GlyphRun] = []
        var clusters: [GlyphCluster] = []
        var instances: [FontID: OpenTypeFace] = [:]
        for (baseFace, segment) in segments {
            try Task.checkCancellation()
            let face: OpenTypeFace
            if let instance = instances[baseFace.id] {
                face = instance
            } else {
                face = try baseFace.instance(for: request, named: named[baseFace.id],
                                             embolden: embolden[baseFace.id, default: 0])
                instances[baseFace.id] = face
            }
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
            }
            if request.orientation != .horizontal { hb_buffer_set_direction(buffer, HB_DIRECTION_TTB) }
            hb_buffer_guess_segment_properties(buffer)
            let features = request.features.values.sorted { $0.key < $1.key }.map { tag, value in
                hb_feature_t(tag: hb_tag_from_string(tag, -1), value: UInt32(clamping: value), start: 0, end: .max)
            }
            hb_shape(face.font, buffer, features, UInt32(features.count))
            var count: UInt32 = 0
            guard let info = hb_buffer_get_glyph_infos(buffer, &count),
                  let positions = hb_buffer_get_glyph_positions(buffer, nil), count > 0 else { continue }
            let starts = Set((0..<Int(count)).map { Int(info[$0].cluster) }).sorted()
            let ends = Dictionary(uniqueKeysWithValues: zip(starts, starts.dropFirst() + [segment.upperBound]))
            var glyphs: [PositionedGlyph] = []
            let scale = request.size / face.scale
            var pen = Point2D(x: 0, y: 0)
            var index = 0
            while index < Int(count) {
                let first = index
                let start = Int(info[index].cluster)
                repeat {
                    if primaryFamilyOnly && info[index].codepoint == 0 { return nil }
                    let position = positions[index]
                    let shift = Point2D(x: Double(position.x_offset) * scale, y: -Double(position.y_offset) * scale)
                    let advance = Point2D(x: Double(position.x_advance) * scale, y: -Double(position.y_advance) * scale)
                    glyphs.append(PositionedGlyph(id: GlyphID(info[index].codepoint), position: Point2D(x: pen.x + shift.x, y: pen.y + shift.y), advance: advance))
                    pen = Point2D(x: pen.x + advance.x, y: pen.y + advance.y)
                    index += 1
                } while index < Int(count) && Int(info[index].cluster) == start
                guard let end = ends[start] else { throw FontError.invalidRun }
                let range = try source.range((bounds.lowerBound + start)..<(bounds.lowerBound + end), in: .utf8)
                clusters.append(GlyphCluster(source: try source.convert(range, to: input.unit),
                                             runIndex: runs.count, glyphRange: first..<index))
            }
            runs.append(try GlyphRun(font: face.id, fontSize: request.size, glyphs: glyphs,
                orientation: request.orientation, runToUser: Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)))
        }
        let variants = instances.values.filter { faces[$0.id] == nil }
        let resources = variants.isEmpty ? self : Self(base: self, variants: variants)
        return try TextBlob(mapping: TextMapping(runs: runs, coverage: input, clusters: clusters, carets: []), fonts: resources)
    }
}
