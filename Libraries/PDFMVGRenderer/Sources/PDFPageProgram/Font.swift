import CoreGraphics
import Foundation
import GraphicsCore
@_spi(PDFText) import GraphicsCoreHB

final class PageFont {
    let fonts: HBFonts
    let face: FontID
    let darkened: HBFonts?
    let darkFace: FontID?
    let simple: Bool
    var widths = [Int: Double]()
    var defaultWidth = 1000.0
    var ids: [Int: Int]?
    var encoding = String.Encoding.windowsCP1252
    var outlines = [Int: (GlyphID, [PathElement2D])]()
    let metrics: FontMetrics
    var outlineBytes = 0
    let byteCount: Int

    init(_ root: Dict) throws {
        simple = name(root, "Subtype") == "TrueType"
        let font: Dict
        if simple {
            font = root
            switch name(root, "Encoding") {
            case "MacRomanEncoding": encoding = .macOSRoman
            case "WinAnsiEncoding": break
            default: throw PDFUnsupported("simple font encoding")
            }
            let first = try integer(root, "FirstChar")
            let a = try require(list(root, "Widths"))
            guard CGPDFArrayGetCount(a) <= 256 else { throw PDFUnsupported("Widths") }
            for i in 0..<CGPDFArrayGetCount(a) { widths[first + i] = try number(a, i) }
        } else {
            var descendant: Dict?
            guard name(root, "Subtype") == "Type0", name(root, "Encoding") == "Identity-H",
                let a = list(root, "DescendantFonts"), CGPDFArrayGetDictionary(a, 0, &descendant)
            else { throw PDFUnsupported("font subtype or CMap") }
            font = try require(descendant)
            var dw: CGFloat = 1000
            if CGPDFDictionaryGetNumber(font, "DW", &dw) { defaultWidth = dw }
            if let w = list(font, "W") {
                var i = 0
                var entries = 0
                while i < CGPDFArrayGetCount(w) {
                    let start = try require(Int(exactly: number(w, i)))
                    i += 1
                    var array: List?
                    guard (0...65535).contains(start), i < CGPDFArrayGetCount(w) else { throw PDFUnsupported("W") }
                    if CGPDFArrayGetArray(w, i, &array), let array {
                        let count = CGPDFArrayGetCount(array)
                        entries += count
                        guard count + start <= 65536, entries <= 65536 else { throw PDFUnsupported("W length") }
                        for j in 0..<count { widths[start + j] = try number(array, j) }
                    } else {
                        let end = try require(Int(exactly: number(w, i)))
                        i += 1
                        entries += end - start + 1
                        guard end >= start, end <= 65535, entries <= 65536 else { throw PDFUnsupported("W range") }
                        let width = try number(w, i)
                        for code in start...end { widths[code] = width }
                    }
                    i += 1
                }
            }
        }
        let descriptor = try require(dict(font, "FontDescriptor"), "font descriptor")
        let bytes: Data
        if name(font, "Subtype") == "CIDFontType0", let s = stream(descriptor, "FontFile3"),
            let d = CGPDFStreamGetDictionary(s), name(d, "Subtype") == "CIDFontType0C"
        {
            var cff = CIDFont(data: try decoded(s))
            (bytes, ids) = try cff.unpack()
        } else {
            guard simple || name(font, "Subtype") == "CIDFontType2" else { throw PDFUnsupported("CID font format") }
            bytes = try decoded(require(stream(descriptor, "FontFile2"), "embedded TrueType"))
            if let s = stream(font, "CIDToGIDMap") {
                let m = try decoded(s)
                guard m.count <= 131072, m.count % 2 == 0 else { throw PDFUnsupported("CIDToGIDMap length") }
                var indices = [Int: Int]()
                for j in 0..<(m.count / 2) { indices[j] = Int(m[j * 2]) * 256 + Int(m[j * 2 + 1]) }
                ids = indices
            } else if has(font, "CIDToGIDMap"), name(font, "CIDToGIDMap") != "Identity" {
                throw PDFUnsupported("CIDToGIDMap")
            }
        }
        byteCount = bytes.count
        fonts = try HBFonts(files: [], embedded: [bytes])
        // CID CFF body fonts benefit from symmetric stem darkening.
        // Use a separate face so the original instance and PDF metrics stay intact.
        darkened = name(font, "Subtype") == "CIDFontType0" ? try fonts.darkenedPDFOutlines(strength: 0.013) : nil
        darkFace = darkened?.fonts.first
        face = try require(fonts.fonts.first, "embedded face")
        if let native = try? fonts.face(face) {
            metrics = native.metrics
        } else {
            // A bare CID CFF stream has no hhea. PDF descriptor metrics are in thousandths.
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CGPDFDictionaryGetNumber(descriptor, "Ascent", &ascent)
            CGPDFDictionaryGetNumber(descriptor, "Descent", &descent)
            metrics = try FontMetrics(
                unitsPerEm: 1000, ascent: max(0, ascent / 1000), descent: max(0, -descent / 1000), leading: 0,
                capHeight: nil, xHeight: nil)
        }
    }

    func glyph(_ code: Int, darken: Bool) throws -> (GlyphID, [PathElement2D]) {
        // Both simple codes and Identity-H CIDs fit in the low 16 bits.
        let key = darken ? code | (1 << 16) : code
        if let result = outlines[key] { return result }
        var scalar: Unicode.Scalar?
        if simple {
            guard widths[code] != nil else { throw PDFUnsupported("missing width") }
            scalar = try require(
                String(data: Data([UInt8(code)]), encoding: encoding)?.unicodeScalars.first, "encoding")
        }
        let index = try ids.map { try require($0[code], "unmapped CID") } ?? code
        let glyph = try fonts.embeddedGlyph(face, scalar: scalar, index: UInt32(index))
        let source = darken ? try require(darkened) : fonts
        let id = darken ? try require(darkFace) : face
        let outline = try require(source.outline(glyph, in: id), "glyph outline")
        let cost = outline.count * MemoryLayout<PathElement2D>.stride + 64
        if outlineBytes + cost <= 2 << 20 {
            outlineBytes += cost
            outlines[key] = (glyph, outline)
        }
        return (glyph, outline)
    }
}

/// Owned by a single document actor. CGPDF dictionary identities must never
/// escape to a different document or outlive their backing page resources.
package final class PageFontCache {
    private var entries = [Dict: (PageFont, CGPDFPage)]()
    private var bytes = 0
    package init() {}

    func load(_ d: Dict, page: CGPDFPage) throws -> PageFont {
        if let entry = entries[d] { return entry.0 }
        let entry = try PageFont(d)
        if entries.count >= 8 || bytes + entry.byteCount > 16 << 20 {
            entries.removeAll()
            bytes = 0
        }
        if entry.byteCount <= 16 << 20 {
            bytes += entry.byteCount
            entries[d] = (entry, page)
        }
        return entry
    }
}

/// Only immutable outlines actually used on this page enter a compiled scene.
struct PageOutlines: FontResources {
    var faces = [FontID: FontFace]()
    var paths = [FontID: [GlyphID: [PathElement2D]]]()
    var fonts: Set<FontID> { Set(faces.keys) }
    func face(_ id: FontID) throws -> FontFace { try require(faces[id], "PDF face") }
    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]? {
        try require(paths[font]?[glyph], "PDF glyph")
    }
    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        throw PDFUnsupported("bitmap font")
    }
}
