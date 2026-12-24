import CHarfBuzz
import CoreGraphics
import Foundation
import GraphicsCore
import ImageIO

/// A collection of application-supplied OpenType fonts. It does not register system fonts.
public struct HarfBuzzFonts: FontResources {
    public let scope: SIMD2<UInt64>
    private let faces: [FontID: OpenTypeFace]
    private let ordered: [OpenTypeFace]

    public init(files: [URL]) throws {
        let scope = SIMD2(UInt64.random(in: .min ... .max), UInt64.random(in: .min ... .max))
        self.scope = scope
        ordered = try files.enumerated().flatMap { fileIndex, file in
            guard let blob = hb_blob_create_from_file_or_fail(file.path) else {
                throw FontError.invalidResource
            }
            defer { hb_blob_destroy(blob) }
            let count = hb_face_count(blob)
            guard count > 0 else { throw FontError.invalidResource }
            return try (0..<count).map { faceIndex in
                let id = FontID(scope: scope, instance: SIMD2(UInt64(fileIndex), UInt64(faceIndex)))
                return try OpenTypeFace(blob: blob, index: faceIndex, id: id)
            }
        }
        faces = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0) })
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
            capHeight: height(HB_OT_METRICS_TAG_CAP_HEIGHT), xHeight: height(HB_OT_METRICS_TAG_X_HEIGHT)))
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
    let font: OpaquePointer
    let id: FontID
    let units: Int
    let names: [String]
    let weight: Double
    let width: Double
    let italic: Bool
    var scale: Double { Double(units) }

    init(blob: OpaquePointer, index: UInt32, id: FontID) throws {
        guard let face = hb_face_create_or_fail(blob, index) else { throw FontError.invalidResource }
        defer { hb_face_destroy(face) }
        units = Int(hb_face_get_upem(face))
        guard units > 0, hb_face_get_glyph_count(face) > 0 else { throw FontError.invalidResource }
        self.id = id
        font = hb_font_create(face)!
        hb_ot_font_set_funcs(font)
        let english = hb_language_from_string("en", -1)
        names = [HB_OT_NAME_ID_TYPOGRAPHIC_FAMILY, HB_OT_NAME_ID_FONT_FAMILY,
                 HB_OT_NAME_ID_FULL_NAME, HB_OT_NAME_ID_POSTSCRIPT_NAME].compactMap { name in
            let length = hb_ot_name_get_utf8(face, name.rawValue, english, nil, nil)
            guard length > 0, length < 4096 else { return nil }
            var capacity = length + 1
            var bytes = [UInt8](repeating: 0, count: Int(capacity))
            bytes.withUnsafeMutableBytes {
                _ = hb_ot_name_get_utf8(face, name.rawValue, english, &capacity, $0.baseAddress?.assumingMemoryBound(to: CChar.self))
            }
            return String(decoding: bytes.prefix(Int(capacity)), as: UTF8.self).lowercased()
        }
        weight = Double(hb_style_get_value(font, HB_STYLE_TAG_WEIGHT))
        width = Double(hb_style_get_value(font, HB_STYLE_TAG_WIDTH)) / 100
        italic = hb_style_get_value(font, HB_STYLE_TAG_ITALIC) > 0
        hb_font_make_immutable(font)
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
    static func familySuffix(for language: String?) -> String {
        let parts = language?.lowercased().split(separator: "-") ?? []
        switch parts.first {
        case "ja": return "jp"
        case "ko": return "kr"
        case "zh", "yue":
            if parts.contains("hk") || parts.contains("mo") { return "hk" }
            if parts.contains("hant") || parts.contains("tw") || parts.first == "yue" { return "tc" }
            return "sc"
        default: return "sc"
        }
    }

    static func preferredFamilies(for language: String?) -> [String] {
        let suffix = familySuffix(for: language)
        let systemFamilies: [String]
        switch suffix {
        case "jp": systemFamilies = ["hiragino sans", "hiragino kaku gothic pro-n"]
        case "kr": systemFamilies = ["apple sd gothic neo"]
        case "hk": systemFamilies = ["pingfang hk", "pingfang tc"]
        case "tc": systemFamilies = ["pingfang tc"]
        default: systemFamilies = ["pingfang sc", "hiragino sans gb"]
        }
        return ["noto sans cjk " + suffix, "noto serif cjk " + suffix] + systemFamilies
    }

    static func containsCJKScript(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch hb_unicode_script(hb_unicode_funcs_get_default(), scalar.value) {
            case HB_SCRIPT_HAN, HB_SCRIPT_HIRAGANA, HB_SCRIPT_KATAKANA,
                 HB_SCRIPT_HANGUL, HB_SCRIPT_BOPOMOFO:
                return true
            default:
                return false
            }
        }
    }
}

extension HarfBuzzFonts {
    /// Shapes a text range with the supplied faces, selecting fallback at grapheme boundaries.
    public func shape(_ input: GraphicsCore.TextRange, request: FontRequest) throws -> TextBlob {
        guard request.descriptor.variations.isEmpty else { throw FontError.unsupported }
        let source = input.source
        let bounds = try source.convert(input, to: .utf8).bounds
        let text = String(decoding: Array(source.text.utf8).dropFirst(bounds.lowerBound).prefix(bounds.count), as: UTF8.self)
        let italic: Bool
        switch request.style {
        case .normal: italic = false
        case .italic, .oblique: italic = true
        }
        func ranked(_ faces: [OpenTypeFace]) -> [OpenTypeFace] {
            faces.sorted {
                func distance(_ face: OpenTypeFace) -> Double {
                    abs(face.weight - request.descriptor.weight)
                        + 100 * abs(face.width - request.descriptor.width)
                        + (face.italic == italic ? 0 : 1000)
                }
                return distance($0) < distance($1)
            }
        }
        let requested = ([request.descriptor.face].compactMap { $0 } + request.descriptor.families)
            .flatMap { family in ranked(ordered.filter { $0.names.contains(family.lowercased()) }) }
        let fallback = ranked(ordered)
        guard let primary = (requested.first ?? fallback.first) else { throw FontError.missingGlyph }
        let localized = CJKFallback.preferredFamilies(for: request.language)
            .flatMap { family in fallback.filter { $0.names.contains(family) } }
        var segments: [(OpenTypeFace, Range<Int>)] = []
        var offset = 0
        for character in text {
            let end = offset + String(character).utf8.count
            let face = requested.first { $0.covers(character) }
                ?? (CJKFallback.containsCJKScript(character) ? localized.first { $0.covers(character) } : nil)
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
        for (face, segment) in segments {
            try Task.checkCancellation()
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
        return try TextBlob(mapping: TextMapping(runs: runs, coverage: input, clusters: clusters, carets: []), fonts: self)
    }
}
