import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
@_spi(PDFText) import GraphicsCoreHB

final class PageFont {
    let fonts: HBFonts
    let face: FontID
    let simple: Bool
    var widths = [Int: Double]()
    var defaultWidth = 1000.0
    var ids: [Int: Int]?
    var encoding = String.Encoding.windowsCP1252
    var outlines = [Int: (GlyphID, CGPath, Int)]()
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
        face = try require(fonts.fonts.first, "embedded face")
    }

    func glyph(_ code: Int) throws -> (GlyphID, CGPath, Int) {
        if let result = outlines[code] { return result }
        var scalar: Unicode.Scalar?
        if simple {
            guard widths[code] != nil else { throw PDFUnsupported("missing width") }
            scalar = try require(
                String(data: Data([UInt8(code)]), encoding: encoding)?.unicodeScalars.first, "encoding")
        }
        let index = try ids.map { try require($0[code], "unmapped CID") } ?? code
        let glyph = try fonts.embeddedGlyph(face, scalar: scalar, index: UInt32(index))
        let outline = try require(fonts.outline(glyph, in: face), "glyph outline")
        let path = try GraphicsCG.path(outline)
        outlines[code] = (glyph, path, outline.count)
        return (glyph, path, outline.count)
    }
}
