import CoreGraphics
import Foundation
import GraphicsCore
import PDFObjectStore

/// Embed only retained outlines and their Unicode clusters. No source font
/// streams or unused character mappings enter a sanitized document.
final class OutputFont {
    let name: String
    let base: String
    private var box = CGRect.null
    private var entries = [(String, String, String)]()
    private var codes = [String: Int]()
    init(_ name: String, _ base: String) {
        self.name = name
        self.base = base
    }

    func code(glyph: UInt16, text: String, advance: Double, path: () throws -> [PathElement2D]?,
              writer: PDFObjectStore.Writer) throws -> Int? {
        let unicode = text.utf16.map { String(format: "%04X", $0) }.joined()
        let outline = try path()
        let width = try outputNumber(advance)
        var commands = "\(width) 0 d0\n"
        if let outline, !outline.isEmpty {
            commands += try outputPath(outline) + "f\n"
        } else if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PDFUnsupported("missing glyph outline")
        }
        // The same initial GID and Unicode can have different mark offsets.
        let key = "\(glyph):\(unicode):\(commands)"
        if let code = codes[key] { return code }
        guard entries.count < 255 else { return nil }
        if let outline, !outline.isEmpty { box = box.union(try PDFContour(outline).boundingBox.platform) }
        entries.append((width, try writer.stream(Data(commands.utf8)), unicode))
        codes[key] = entries.count
        return entries.count
    }

    func write(_ writer: PDFObjectStore.Writer) throws -> String {
        var cmap = """
            /CIDInit /ProcSet findresource begin
            12 dict begin begincmap
            /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
            /CMapName /SynUnicode def /CMapType 2 def
            1 begincodespacerange <00> <FF> endcodespacerange\n
            """
        var names = "", procedures = "", widths = ""
        for (i, entry) in entries.enumerated() {
            if i % 100 == 0 { cmap += "\(min(100, entries.count - i)) beginbfchar\n" }
            cmap += String(format: "<%02X> <%@>\n", i + 1, entry.2)
            if i % 100 == 99 || i == entries.count - 1 { cmap += "endbfchar\n" }
            names += " /g\(i)"
            procedures += " /g\(i) \(entry.1)"
            widths += " \(entry.0)"
        }
        cmap += "endcmap CMapName currentdict /CMap defineresource pop end end\n"
        let unicode = try writer.stream(Data(cmap.utf8))
        let b = box.isNull ? CGRect(x: 0, y: 0, width: 1, height: 1) : box.integral
        let bbox = try [b.minX, b.minY, b.maxX, b.maxY].map(outputNumber).joined(separator: " ")
        let safe = base.utf8.map { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            ? String(UnicodeScalar($0)) : String(format: "#%02X", $0) }.joined()
        return try writer.append(Data("""
            << /Type /Font /Subtype /Type3 /BaseFont /\(safe) /FontBBox [\(bbox)]
            /FontMatrix [0.001 0 0 0.001 0 0] /FirstChar 1 /LastChar \(entries.count)
            /Widths [\(widths)] /Encoding << /Type /Encoding /Differences [1 \(names)] >>
            /Resources << >> /CharProcs << \(procedures) >> /ToUnicode \(unicode) >>
            """.utf8))
    }
}

extension PDFOutputPage {
    @_spi(PDFRendering) public func glyph(_ glyph: UInt16, text: String, font: String, size: Double,
        matrix: CGAffineTransform, advance: Double, outline: () throws -> CGPath?) throws {
        try writeGlyph(glyph, text: text, font: font, size: size, matrix: matrix, advance: advance) {
            try outline().map { try PDFGeometry.path($0) }
        }
    }

    func writeGlyph(_ glyph: UInt16, text: String, font: String, size: Double,
                    matrix: CGAffineTransform, advance: Double, outline: () throws -> [PathElement2D]?) throws {
        guard !font.isEmpty, !text.isEmpty, size > 0 else { throw PDFUnsupported("output glyph") }
        var subset = fonts.last { $0.base == font }
        var code = try subset?.code(glyph: glyph, text: text, advance: advance, path: outline, writer: writer)
        if code == nil {
            let next = OutputFont("F\(fonts.count)", font)
            code = try next.code(glyph: glyph, text: text, advance: advance, path: outline, writer: writer)
            subset = next
            fonts.append(next)
        }
        let tm = try [matrix.a, matrix.b, matrix.c, matrix.d, matrix.tx, matrix.ty].map(outputNumber).joined(separator: " ")
        let value = String(format: "%02X", try require(code))
        emit(try "BT /\(require(subset).name) \(outputNumber(size)) Tf \(tm) Tm <\(value)> Tj ET")
    }
}
