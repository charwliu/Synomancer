@_spi(Rendering) import GraphicsCore
import CoreGraphics
import Foundation
import PDFObjectStore

/// Annotation-free pixels and native text from the same revision.
public struct PDFOCRInput: Sendable {
    public let page: Int
    public let pixels: RasterPixels
    /// From bottom-left pixel coordinates to unrotated PDF user coordinates.
    public let toPage: Affine2D
    public let words: [PDFReadingLine]
    public let bounds: Rect2D

    public init(page: Int, pixels: RasterPixels, toPage: Affine2D, words: [PDFReadingLine], bounds: Rect2D? = nil) throws {
        guard pixels.space == .sRGB, !pixels.isMask else { throw PDFUnsupported("OCR pixel format") }
        _ = try Geometry64.inverse(toPage)
        self.page = page
        self.pixels = pixels
        self.toPage = toPage
        self.words = words
        self.bounds = try Geometry64.checked(bounds ?? Rect2D(x: 0, y: 0, width: Double(pixels.width),
            height: Double(pixels.height)).applying(toPage))
    }

    public init(page: Int, pixels: RasterPixels, geometry: PageGeometry, words: [PDFReadingLine]) throws {
        let size = geometry.pageSize
        let grid = Affine2D(a: size.width / Double(pixels.width), b: 0,
            c: 0, d: -size.height / Double(pixels.height), tx: 0, ty: size.height)
        try self.init(page: page, pixels: pixels,
                      toPage: grid.concatenating(Geometry64.inverse(geometry.pageTransform)), words: words)
    }

    /// Map a normalized bottom-left Vision observation onto the source page.
    @_spi(PDFRendering) public func observation(_ normalized: Rect2D) throws
        -> (bounds: Rect2D, start: Point2D, end: Point2D, height: Double)? {
        let width = Double(pixels.width), height = Double(pixels.height)
        let rect = try Geometry64.checked(normalized).applying(Affine2D(scaleX: width, y: height))
        let visible = rect.intersection(bounds.applying(try Geometry64.inverse(toPage)))
        let target = visible.applying(toPage).intersection(bounds)
        guard !target.isEmpty else { return nil }
        let baseline = visible.minY + visible.height * 0.15
        let start = Point2D(x: visible.minX, y: baseline).applying(toPage)
        let end = Point2D(x: visible.maxX, y: baseline).applying(toPage)
        return (target, start, end, visible.height * hypot(toPage.c, toPage.d))
    }
}

/// A line in unrotated PDF user space. The baseline direction follows the scan.
public struct PDFOCRLine: Sendable {
    public let text: String
    public let start, end: Point2D
    public let height: Double

    @_disfavoredOverload public init(text: String, start: CGPoint, end: CGPoint, height: Double) {
        self.init(text: text, start: Point2D(start), end: Point2D(end), height: height)
    }

    public init(text: String, start: Point2D, end: Point2D, height: Double) {
        self.text = text
        self.start = start
        self.end = end
        self.height = height
    }
}

extension PDFEditingDocument {
    public func addOCR(_ lines: [PDFOCRLine], page: Int, expected: UUID) throws {
        guard calculation == nil else { throw PDFUnsupported("calculated form") }
        guard expected == revision else { throw PDFUnsupported("stale OCR result") }
        let candidate = try PDFOCRTextLayer.write(into: data, pages: [page: lines])
        try publish(candidate)
    }
}

public enum PDFOCRTextLayer {
    /// One-based page numbers. Preserve the original file and all annotation objects.
    public static func write(into source: Data, pages: [Int: [PDFOCRLine]]) throws -> Data {
        // The immutable reading index rejects encrypted input, including attachment-only encryption.
        let doc = try PDFDocumentRef(data: source)
        guard !pages.isEmpty else { throw PDFUnsupported("OCR permissions or pages") }
        let store = try PDFObjectStore(source)
        guard store.pages.count == doc.numberOfPages else { throw PDFUnsupported("OCR page tree") }
        var characters = Set<Unicode.Scalar>()
        var remaining = 2_000_000
        for (n, lines) in pages {
            guard (1...doc.numberOfPages).contains(n), lines.count <= 8192 else { throw PDFUnsupported("OCR page") }
            var count = 0
            for line in lines {
                try Task.checkCancellation()
                let length = line.text.unicodeScalars.count
                count += length
                remaining -= length
                guard remaining >= 0, count <= 50_000, length > 0,
                      line.height > 0, line.start != line.end,
                      [line.start.x, line.start.y, line.end.x, line.end.y, line.height]
                        .allSatisfy({ $0.isFinite && abs($0) < 1e7 }) else {
                    throw PDFUnsupported("invalid OCR line")
                }
                characters.formUnion(line.text.unicodeScalars)
            }
        }
        guard !characters.isEmpty, characters.count < Int(UInt16.max) else { throw PDFUnsupported("OCR alphabet") }
        let alphabet = characters.sorted()
        let codes = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($0.element, $0.offset + 1) })
        let writer = Writer(store: store)
        let font = try writer.appendFont(alphabet)
        let name = "SynomancerOCR\(font.token.prefix(while: { $0.isNumber }))"
        for n in pages.keys.sorted() {
            try Task.checkCancellation()
            guard let lines = pages[n], !lines.isEmpty else { continue }
            let overlay = try contents(lines, font: name, codes: codes)
            try writer.attach(overlay, font: font, named: name, to: store.pages[n - 1])
        }
        let candidate = try store.export()
        let parsed = try PDFObjectStore(candidate)
        let reopened = try PDFDocumentRef(store: parsed)
        guard reopened.numberOfPages == doc.numberOfPages, parsed.pages == store.pages else {
            throw PDFUnsupported("OCR page identity")
        }
        for (n, lines) in pages where !lines.isEmpty {
            try Task.checkCancellation()
            guard let d = reopened.page(at: n)?.dictionary, let resources = dict(.stored(d), "Resources"),
                  let fonts = dict(resources, "Font"), let embedded = dict(fonts, name),
                  stream(embedded, "ToUnicode") != nil, list(.stored(d), "Contents") != nil else {
                throw PDFUnsupported("OCR layer verification")
            }
        }
        return candidate
    }

    private static func contents(_ lines: [PDFOCRLine], font: String,
                                 codes: [UnicodeScalar: Int]) throws -> String {
        let instructions = try lines.map { line -> String in
            let start = line.start
            let end = line.end
            let height = line.height
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            let encoded = line.text.unicodeScalars.compactMap { codes[$0] }
            guard encoded.count == line.text.unicodeScalars.count, length > 0,
                  [start.x, start.y, height, length].allSatisfy({ $0.isFinite && abs($0) < 10_000_000 })
            else { throw PDFUnsupported("OCR baseline") }
            let fontSize = max(height * 0.85, 0.01)
            let scale = length / (Double(encoded.count) * fontSize)
            let cosine = dx / length
            let sine = dy / length
            let transform = [scale * cosine, scale * sine, -sine, cosine, start.x, start.y]
                .map(number).joined(separator: " ")
            let value = encoded.map { String(format: "%04X", $0) }.joined()
            return "/\(font) \(number(fontSize)) Tf\n\(transform) Tm\n<\(value)> Tj"
        }
        return "q\nBT\n3 Tr\n" + instructions.joined(separator: "\n") + "\nET\nQ\n"
    }

    private static func number(_ value: Double) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double(value))
    }
}

private struct Writer {
    let store: PDFObjectStore

    func append(_ value: Data) throws -> PDFObjectReference {
        let id = try store.allocate()
        try store.replace(id, with: value)
        return id
    }

    private func stream(_ value: String) -> Data {
        Data("<< /Length \(value.utf8.count) >>\nstream\n\(value)\nendstream".utf8)
    }

    func appendFont(_ characters: [UnicodeScalar]) throws -> PDFObjectReference {
        var mapping = "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
        mapping += "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n"
        mapping += "/CMapName /SynomancerOCR def\n/CMapType 2 def\n1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n"
        for lower in stride(from: 0, to: characters.count, by: 100) {
            let upper = min(lower + 100, characters.count)
            mapping += "\(upper - lower) beginbfchar\n"
            for index in lower..<upper {
                let target = String(characters[index]).utf16.map { String(format: "%04X", $0) }.joined()
                mapping += "<\(String(format: "%04X", index + 1))> <\(target)>\n"
            }
            mapping += "endbfchar\n"
        }
        mapping += "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
        let unicode = try append(stream(mapping))
        let descriptor = try append(Data("""
            << /Type /FontDescriptor /FontName /Helvetica /Flags 4 /FontBBox [0 -200 1000 900]
            /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>
            """.utf8))
        let descendant = try append(Data("""
            << /Type /Font /Subtype /CIDFontType2 /BaseFont /Helvetica
            /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
            /FontDescriptor \(descriptor.token) /CIDToGIDMap /Identity /DW 1000 >>
            """.utf8))
        return try append(Data("""
            << /Type /Font /Subtype /Type0 /BaseFont /Helvetica /Encoding /Identity-H
            /DescendantFonts [\(descendant.token)] /ToUnicode \(unicode.token) >>
            """.utf8))
    }

    func attach(_ text: String, font: PDFObjectReference, named name: String, to ref: PDFObjectReference) throws {
        let page = try require(store.object(ref).dictionary)
        var ancestor = page
        var depth = 0
        while ancestor["Resources"] == nil, let parent = ancestor["Parent"] {
            depth += 1
            guard depth < 64 else { throw PDFUnsupported("OCR resource depth") }
            ancestor = try store.dictionary(parent)
        }
        let resources = try ancestor["Resources"].map(store.dictionary) ?? [:]
        let fonts = try resources["Font"].map(store.dictionary) ?? [:]
        guard fonts[name] == nil else { throw PDFUnsupported("OCR font name collision") }
        let updated = try PDFObjectStore.encode(fonts, replacing: [name: Data(font.token.utf8)])
        let resourceBytes = try PDFObjectStore.encode(resources, replacing: ["Font": updated])
        var sequence = [String]()
        var overlay = text
        if let contents = page["Contents"] {
            let values = try store.resolve(contents).array ?? [contents]
            guard values.count <= 4094 else { throw PDFUnsupported("OCR stream count") }
            sequence.append(try append(stream("q\n")).token)
            for value in values { sequence.append(try require(value.reference, "OCR content stream").token) }
            overlay = "\nQ\n" + overlay
        }
        sequence.append(try append(stream(overlay)).token)
        let bytes = Data(("[" + sequence.joined(separator: " ") + "]").utf8)
        try store.replace(ref, with: PDFObjectStore.encode(page, replacing: [
            "Resources": resourceBytes, "Contents": bytes
        ]))
    }
}
