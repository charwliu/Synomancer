@_spi(Rendering) import class GraphicsCore.PathBuffer2D
import enum GraphicsCore.PathElement2D
import struct GraphicsCore.Size2D
@_spi(Rendering) import enum GraphicsCore.Geometry64
@_spi(PDFRendering) import class GraphicsCore.RasterPixels
@_spi(PDFRendering) import struct GraphicsCore.RasterCanvas
import struct GraphicsCore.Point2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Affine2D
import CoreGraphics
import Metal
import PDFCatalogCore
@testable import PDFRenderer
@testable import PDFViewer
import XCTest

@testable @_spi(PDFRendering) import PDFCore

func fixture(
    _ content: String, rotation: Int = 0, form: String = "", annotation: String = "", font: Data = Data(),
    openType: Bool = false, type1C: Bool = false, mask: String = "", rgb: Bool = false, cid: Bool = false, second: String? = nil, branches: Bool = false,
    secondAnnotation: String = "",
    catalog: String = "", baseFont: String? = nil, ocr: Bool = false, continuation: String? = nil, extraObjects: [String] = [],
    pageBoxes: String = "/MediaBox [0 0 96 80] /CropBox [8 10 88 70]", additionalPages: [String] = []
) -> Data {
    func stream(_ body: String, _ attributes: String = "") -> String {
        "<< \(attributes) /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
    }
    let hex = Array("0123456789ABCDEF".utf8)
    let encoded = String(decoding: font.flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }, as: UTF8.self) + ">"
    var objects = [
        "<< /Type /Catalog /Pages 2 0 R \(catalog) >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /Resources << /Font << /F 6 0 R /G 9 0 R >> /XObject << /Fm 5 0 R /Im 8 0 R >> /ExtGState << /A << /ca 0.5 >> >> >> >>",
        "<< /Type /Page /Parent 2 0 R \(pageBoxes) /Rotate \(rotation) /Contents 4 0 R \(annotation) >>",
        stream(content),
        stream(form, "/Type /XObject /Subtype /Form /BBox [0 0 10 10] /Matrix [1 0 0 1 8 10]"),
        cid
        ? "<< /Type /Font /Subtype /Type0 /Encoding /Identity-H /DescendantFonts [<< /Subtype /CIDFontType2 /DW 600 /FontDescriptor << /FontFile2 7 0 R >> >>] >>"
        : "<< /Type /Font /Subtype /TrueType /BaseFont /ArialMT /Encoding /WinAnsiEncoding /FirstChar 65 /LastChar 66 /Widths [600 650] /FontDescriptor << /FontFile2 7 0 R >> >>",
        stream(encoded, type1C ? "/Subtype /Type1C /Filter /ASCIIHexDecode" : openType ? "/Subtype /OpenType /Filter /ASCIIHexDecode" : "/Filter /ASCIIHexDecode"),
        stream(
            rgb ? "123456ABCDEF>" : "00FF>",
            "/Type /XObject /Subtype /Image /Width 2 /Height 1 /ColorSpace /\(rgb ? "DeviceRGB" : "DeviceGray") /BitsPerComponent 8 /Filter /ASCIIHexDecode \(mask)"
        ),
        "<< /Type /Font /Subtype /TrueType /BaseFont /ArialMT /Encoding /MacRomanEncoding /FirstChar 65 /LastChar 66 /Widths [400 450] /FontDescriptor << /FontFile2 7 0 R >> >>",
    ]
    if ocr {
        objects[5] = """
            << /Type /Font /Subtype /Type0 /BaseFont /Helvetica /Encoding /Identity-H /ToUnicode 7 0 R
            /DescendantFonts [<< /Subtype /CIDFontType2 /DW 1000 /CIDToGIDMap /Identity
            /FontDescriptor << /Ascent 800 /Descent -200 >> >>] >>
            """
        objects[6] = stream("2 beginbfchar <0001> <4E2D> <0002> <D83DDE00> endbfchar")
    }
    if let baseFont {
        objects[5] = "<< /Type /Font /Subtype /Type1 /BaseFont /\(baseFont) >>"
        objects[8] = "<< /Type /Font /Subtype /Type1 /BaseFont /Courier-Bold /Encoding /WinAnsiEncoding >>"
    }
    if let second {
        objects[1] = objects[1].replacingOccurrences(of: "[3 0 R] /Count 1", with: "[3 0 R 10 0 R] /Count 2")
        objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 96 80] /Contents 11 0 R \(secondAnnotation) >>")
        objects.append(stream(second))
        if branches {
            objects[1] = "<< /Type /Pages /Count 2 /Kids [12 0 R 13 0 R] >>"
            objects[2] = "<< /Type /Page /Parent 12 0 R /Contents 4 0 R >>"
            objects[9] = "<< /Type /Page /Parent 13 0 R /Contents 11 0 R >>"
            objects.append("<< /Type /Pages /Parent 2 0 R /Count 1 /Kids [3 0 R] /MediaBox [0 0 96 80] /CropBox [8 10 88 70] /Rotate 90 /Resources <<>> >>")
            objects.append("<< /Type /Pages /Parent 2 0 R /Count 1 /Kids [10 0 R] /MediaBox [0 0 96 80] /Resources <<>> >>")
        }
    }
    if let continuation {
        objects[1] = objects[1].replacingOccurrences(of: "/F 6 0 R", with: "/F 6 0 R /SynomancerOCR6 6 0 R")
        objects[2] = objects[2].replacingOccurrences(of: "/Contents 4 0 R",
                                                     with: "/Contents [4 0 R \(objects.count + 1) 0 R]")
        objects.append(stream(continuation))
    }
    objects.append(contentsOf: extraObjects)
    if !additionalPages.isEmpty {
        precondition(second == nil)
        var kids = ["3 0 R"]
        for body in additionalPages {
            kids.append("\(objects.count + 1) 0 R")
            objects.append("<< /Type /Page /Parent 2 0 R \(pageBoxes) /Contents \(objects.count + 2) 0 R \(annotation) >>")
            objects.append(stream(body))
        }
        objects[1] = objects[1].replacingOccurrences(of: "[3 0 R] /Count 1",
            with: "[\(kids.joined(separator: " "))] /Count \(kids.count)")
    }
    var pdf = "%PDF-1.7\n"
    var xref = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
    for (i, obj) in objects.enumerated() {
        xref += String(format: "%010d 00000 n \n", pdf.utf8.count)
        pdf += "\(i+1) 0 obj\n\(obj)\nendobj\n"
    }
    let offset = pdf.utf8.count
    pdf += xref + "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(offset)\n%%EOF\n"
    return Data(pdf.utf8)
}

func program(_ data: Data) throws -> PageProgram {
    let doc = try PDFDocumentRef(data: data)
    let page = try XCTUnwrap(doc.page(at: 1))
    return try PageProgram(page: page, geometry: PageGeometry(page))
}

final class ProgramTests: XCTestCase {
    func testCatalogAndContourRevision() throws {
        let content = "q 2 0 0 3 5 7 cm /Span << /MCID 0 >> BDC BT 3 Tr (x) Tj ET 1 2 m 4 2 l 4 5 l h f EMC Q"
        let bytes = fixture(content, annotation: "/Annots [<< /Subtype /Text /Rect [1 2 3 4] /NM (a) >>]",
                            catalog: "/StructTreeRoot << /Type /StructTreeRoot >>")
        let catalog = try XCTUnwrap(PDFCatalogSource(url: URL(fileURLWithPath: "/unused"), data: bytes))
        let page = try XCTUnwrap(catalog.cover)
        let inspection = try catalog.inspection()
        XCTAssertTrue(inspection.allowsEditing && inspection.hasLibraryAnnotations && !inspection.linksOnly)
        XCTAssertTrue(try catalog.verifiesSnapshot(["a": 1]))
        XCTAssertFalse(try catalog.verifiesSnapshot(["a": 2]))
        var count = 0
        try catalog.forEachAnnotation(on: 1) { record, item in
            count += 1
            XCTAssertEqual(item, page.dictionary["Annots"]?[record.index])
        }
        XCTAssertEqual(count, 1)
        let paths = try page.stretchedTextContours()
        XCTAssertEqual(paths.count, 1)
        XCTAssertEqual(paths.first?.boundingBoxOfPath, CGRect(x: 7, y: 13, width: 6, height: 9))
        for invalid in [content + " Q", content.replacingOccurrences(of: "3 Tr", with: "0 Tr")] {
            let doc = try PDFDocumentRef(data: fixture(invalid, catalog: "/StructTreeRoot << >>"))
            XCTAssertTrue(try XCTUnwrap(doc.page(at: 1)).stretchedTextContours().isEmpty)
        }
    }

    func testNativeWriterResourcesAndRotatedOCR() throws {
        let body = "q 12 0 0 8 20 30 cm /Im Do Q"
        let data = fixture(body, rotation: 90, annotation: "/Flag true /Text (abc) /Alias 8 0 R")
        let page = try XCTUnwrap(PDFDocumentRef(data: data).page(at: 1))
        XCTAssertEqual(try page.contentData(), Data(body.utf8))
        XCTAssertEqual(page.dictionary["Flag"]?.flag, true)
        XCTAssertEqual(try page.dictionary["Text"]?.stringData(), Data("abc".utf8))
        let image = try XCTUnwrap(page.resources(named: "XObject")?["Im"])
        XCTAssertEqual(image.kind, .stream)
        XCTAssertEqual(image, page.dictionary["Alias"])
        let other = try PDFDocumentRef(data: data)
        XCTAssertNotEqual(image, other.page(at: 1)?.dictionary["Alias"])
        var format = ImagePayloadFormat.jpegEncoded
        XCTAssertEqual(try image.streamData(format: &format), Data([0, 255]))
        XCTAssertEqual(format, .raw)
        XCTAssertThrowsError(try page.dictionary.streamData(format: &format))
        XCTAssertEqual(try page.imageBounds(), [CGRect(x: 20, y: 30, width: 12, height: 8)])
    }

    @MainActor func testStoreBackedPageAndScreenRevision() throws {
        let bytes = fixture("0 g 12 15 34 29 re f", rotation: 90, annotation: "/Annots [10 0 R 11 0 R]",
            catalog: "/OpenAction << /S /GoTo /D [3 0 R /Fit] >>",
            extraObjects: [
                "<< /Subtype /Ink /Rect [12 12 45 45] /InkList [[12 12 35 35]] /C [1 0 0] >>",
                "<< /Subtype /Text /Rect [15 15 25 25] /IRT 10 0 R /StateModel (Review) /State (Completed) >>"
            ])
        let document = try XCTUnwrap(PDFDocument(data: bytes))
        let page = try XCTUnwrap(document.page(at: 0))
        XCTAssertEqual(page.annotations.count, 2)
        XCTAssertTrue(try page.reader.editAccess().allowsEditing)
        let screen = try page.screenRevision()
        let copy = screen.makeRendererDocument()
        XCTAssertFalse(copy === screen.document)
        XCTAssertFalse(copy.catalog.store === screen.document.catalog.store)
        let first = try XCTUnwrap(copy.page(at: 1))
        XCTAssertEqual(try PageGeometry(first).size, CGSize(width: 60, height: 80))
        _ = try PageProgram(page: first, geometry: PageGeometry(first))
        XCTAssertNotNil(page.reader.documentRef)
        let unsafe = fixture("", catalog: "/OpenAction << /S /GoTo /Next [<< /S /JavaScript /JS (ignored) >>] >>")
        let snapshot = try PDFReadingSnapshot(data: unsafe)
        XCTAssertFalse(try snapshot.editAccess().allowsEditing)
        XCTAssertNotNil(snapshot.documentRef)
    }

    func testStoredImageDifferencesAndGeneratedAppearances() throws {
        let source = fixture("q 20 0 0 20 10 20 cm /Im Do Q BT /Custom 8 Tf 20 50 Td (A) Tj ET",
            annotation: """
                /Resources << /XObject << /Im 8 0 R >> /Font << /Custom 10 0 R >> >>
                /Annots [11 0 R 12 0 R]
                """, rgb: true, catalog: "/AcroForm << /Fields [12 0 R] /DA (/Helv 8 Tf 0 g) >>",
            extraObjects: [
                "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /Z] >> >>",
                "<< /Subtype /Ink /Rect [10 10 50 40] /InkList [[12 12 20 35 48 12]] /C [1 0 0] /BS << /W 2 >> >>",
                "<< /Subtype /Widget /FT /Tx /T (Input) /V (abc) /Rect [12 40 72 60] >>"
            ])
        let snapshot = try PDFReadingSnapshot(data: source)
        let page = try XCTUnwrap(snapshot.documentRef?.page(at: 1))
        XCTAssertEqual(try snapshot.text(1).text, "Z")
        XCTAssertNotNil(snapshot.documentRef)
        let program = try PageProgram(page: page, geometry: PageGeometry(page))
        XCTAssertTrue(program.commands.contains { if case .image = $0 { return true }; return false })
        let baseline = try XCTUnwrap(PDFDocumentRef(data: source).page(at: 1))
        let reference = try PageProgram(page: baseline, geometry: PageGeometry(baseline))
        XCTAssertEqual(program.commands.count, reference.commands.count)
        XCTAssertEqual(program.glyphs.count, reference.glyphs.count)
        XCTAssertGreaterThan(program.commands.filter { if case .path = $0 { return true }; return false }.count, 1)
    }

    func testStoredNestedResourcesAndStateAppearance() throws {
        func stream(_ body: String, _ fields: String) -> String {
            "<< \(fields) /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        }
        let form = "/Subtype /Form /BBox [0 0 40 30]"
        let font = "/Type /Font /Subtype /Type1 /BaseFont /Helvetica"
        let local = "/Font << /F 11 0 R >> /XObject << /Fm 12 0 R >>"
        let source = fixture("/Fm Do BT /F 8 Tf 50 40 Td (A) Tj ET",
            annotation: "/Resources << /Font << /F 6 0 R >> /XObject << /Fm 10 0 R >> >> /Annots [14 0 R]",
            baseFont: "Helvetica", extraObjects: [
                stream("/Fm Do", "\(form) /Resources << \(local) >>"),
                "<< \(font) /ToUnicode 13 0 R >>",
                stream("BT /F 8 Tf 10 15 Td (A) Tj ET", form),
                stream("1 beginbfchar <41> <005A> endbfchar", ""),
                "<< /Subtype /Stamp /Rect [10 10 50 40] /AS /On /AP << /N << /On 15 0 R /Off 16 0 R >> >> >>",
                stream("/Fm Do", "\(form) /Matrix [1 0 0 1 3 5] /Resources << /XObject << /Fm 17 0 R >> >>"),
                stream("invalid", form),
                stream("0 0 10 10 re f", form)
            ])
        let snapshot = try PDFReadingSnapshot(data: source)
        let page = try XCTUnwrap(snapshot.documentRef?.page(at: 1))
        let text = try snapshot.text(1).text
        XCTAssertEqual(text.filter { !$0.isWhitespace }.sorted(), ["A", "Z"])
        XCTAssertNotNil(snapshot.documentRef)
        let program = try PageProgram(page: page, geometry: PageGeometry(page))
        XCTAssertEqual(program.commands.filter { if case .path = $0 { return true }; return false }.count, 1)
    }


    func testCloudGeometryInUserSpace() throws {
        let border = try PDFCloudBorder(rect: .init(origin: .init(x: -8, y: 12), size: .init(width: 40, height: 20)),
                                        ellipse: false, width: 2, intensity: 2)
        XCTAssertEqual(border.start.x, -8)
        XCTAssertEqual(border.start.y, 12)
        XCTAssertEqual(border.curves.count, 16)
        XCTAssertEqual(border.curves.last?.end, border.start)
        XCTAssertLessThan(border.bounds.origin.x, -10)
        XCTAssertLessThan(border.bounds.origin.y, 10)
        for curve in border.curves {
            for point in [curve.first, curve.second, curve.end] {
                XCTAssertTrue((0...border.bounds.size.width).contains(point.x - border.bounds.origin.x))
                XCTAssertTrue((0...border.bounds.size.height).contains(point.y - border.bounds.origin.y))
            }
        }
        XCTAssertThrowsError(try PDFCloudBorder(rect: .init(origin: border.start, size: .init(width: .infinity, height: 20)),
                                                ellipse: true, width: 2, intensity: 2))
    }

    #if os(macOS)
        @MainActor func testEmbeddedBitmapAndVectorGlyphsOnMetal() async throws {
            for kind in ["", "-indexed", "-jpeg", "-tiff"] {
                try await checkBitmapGlyphs(kind)
            }
        }

        @MainActor func testSparseCBDTStrikesOnMetal() async throws {
            for index in 1...5 { try await checkBitmapGlyphs("-cbdt\(index)") }
        }

        private func ebdtFont(_ format: Int, depth: UInt8, bits: [UInt8], component: UInt8 = 35,
                              removeOutline: Bool = true, legacy: Bool = false, cbdt: Bool = false,
                              blank: Bool = false) throws -> Data {
            var font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
            func read(_ i: Int, _ n: Int) -> Int { font[i..<(i + n)].reduce(0) { $0 * 256 + Int($1) } }
            func word(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) } }
            func half(_ n: Int) -> Data { word(n).suffix(2) }
            let end = 12 + 16 * read(4, 2)
            func table(_ tag: String) throws -> Int {
                let i = try XCTUnwrap(stride(from: 12, to: end, by: 16).first { font[$0..<($0 + 4)] == Data(tag.utf8) })
                return read(i + 8, 4)
            }
            if removeOutline {
                let step = read(try table("head") + 50, 2) == 1 ? 4 : 2
                let at = try table("loca") + 36 * step
                font.replaceSubrange(at..<(at + step), with: font[(at + step)..<(at + 2 * step)])
            }
            let metrics = Data([blank ? 0 : 2, blank ? 0 : 3, 0, 2, 4, 0, 0, 4])
            let version = cbdt ? 0x30000 : 0x20000
            var bitmap = word(version)
            var entries = Data(), offsets = Data()
            let ids = format >= 8 ? [35, 36] : [36]
            for gid in ids {
                let kind = gid == 35 ? 1 : format
                let header = kind == 5 ? 0 : [1, 2, 8].contains(kind) ? 5 : 8
                var record = Data(metrics.prefix(header))
                if kind >= 8 {
                    if kind == 8 { record.append(0) }
                    record += Data([0, 1, 0, component, 1, 0])
                } else { record += Data(bits) }
                entries += half(gid) + half(gid) + word(ids.count * 8 + offsets.count)
                offsets += half(kind == 5 ? 2 : 1) + half(kind) + word(bitmap.count)
                if kind == 5 { offsets += word(record.count) + metrics }
                else { offsets += word(0) + word(record.count) }
                bitmap += record
            }
            var location = word(version) + word(1) + word(56) + word(entries.count + offsets.count)
            location += word(ids.count) + Data(repeating: 0, count: 28)
            location += half(ids[0]) + half(36) + Data([8, 8, depth, 1])
            location += entries + offsets
            var records = stride(from: 12, to: end, by: 16).map { Data(font[$0..<($0 + 16)]) }
            records.removeAll { ["DSIG", "LTSH"].contains(String(decoding: $0.prefix(4), as: UTF8.self)) }
            let tags = cbdt ? ("CBDT", "CBLC") : legacy ? ("bdat", "bloc") : ("EBDT", "EBLC")
            for (name, table) in [(tags.0, bitmap), (tags.1, location)] {
                while font.count % 4 != 0 { font.append(0) }
                records.append(Data(name.utf8) + word(0) + word(font.count) + word(table.count))
                font += table
            }
            font.replaceSubrange(12..<end, with: records.sorted { $0.lexicographicallyPrecedes($1) }.joined())
            return font
        }

        @MainActor func testSwiftBlankStrike() async throws {
            func pixels(_ data: Data) async throws -> Data {
                let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
                return try XCTUnwrap(image.dataProvider?.data) as Data
            }
            let body = "BT /F 20 Tf 20 30 Td (AB) Tj ET"
            for format in [1, 2, 6, 7] {
                let font = try ebdtFont(format, depth: format == 7 ? 32 : 1, bits: [],
                                        legacy: format == 2, cbdt: format == 7, blank: true)
                let data = fixture(body, font: font)
                let page = try program(data)
                XCTAssertEqual(page.glyphs.count, 2)
                XCTAssertTrue(page.resources.images.isEmpty)
                let actual = try await pixels(data)
                // A has a PDF width of 600, independent of the bitmap's advance.
                let control = try await pixels(fixture("BT /F 20 Tf 32 30 Td (B) Tj ET", font: font))
                XCTAssertEqual(actual, control)
                let editor = try PDFEditingDocument(data: data)
                let runs = try await editor.bodyRuns(page: 1)
                XCTAssertEqual(runs.map(\.text), ["AB"])
                try await editor.replaceBodyText([(XCTUnwrap(runs.first), "BA")])
                let saved = await editor.data
                let reopened = try PDFReadingDocument(data: saved)
                let hits = try await reopened.find("BA")
                XCTAssertEqual(hits.count, 1)
                let edited = try await pixels(saved)
                let expected = try await pixels(fixture("BT /F 20 Tf 20 30 Td (B) Tj ET", font: font))
                XCTAssertEqual(edited, expected)
                let clip = fixture("BT /F 20 Tf 7 Tr 20 30 Td (A) Tj ET 10 15 50 40 re f", font: font)
                let clipped = try await pixels(clip)
                let white = try await pixels(fixture("q Q", font: font))
                XCTAssertEqual(clipped, white)
                XCTAssertNotEqual(control, white)
                if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("blank-strike-\(format).pdf"))
                }
            }
            XCTAssertThrowsError(try program(fixture(body, font: ebdtFont(1, depth: 1, bits: []))))
            XCTAssertThrowsError(try program(fixture(body, font: ebdtFont(6, depth: 1, bits: [255], blank: true))))
        }

        func testEBDTCoverageAndComponents() throws {
            let binary: [UInt8] = [255, 0, 255, 0, 255, 0]
            let shifted: [UInt8] = [0, 255, 0, 0, 0, 255]
            let cases: [(Int, UInt8, [UInt8], [UInt8])] = [
                (1, 1, [0xa0, 0x40], binary), (2, 1, [0xa8], binary),
                (5, 2, [0xcc, 0xc0], binary), (6, 4, [0xf8, 0, 0x0f, 0xf0], [255, 136, 0, 0, 255, 255]),
                (7, 8, [255, 7, 99, 0, 23, 255], [255, 7, 99, 0, 23, 255]),
                (8, 1, [0xa0, 0x40], shifted), (9, 1, [0xa0, 0x40], shifted)
            ]
            let body = "BT /F 16 Tf 20 30 Td (AB) Tj ET"
            for (kind, depth, bits, expected) in cases {
                let page = try program(fixture(body, font: ebdtFont(kind, depth: depth, bits: bits)))
                let resources = try XCTUnwrap(page.resources.fonts)
                let face = try XCTUnwrap(resources.fonts.first)
                let glyph = page.glyphs[0].id
                XCTAssertNil(try resources.outline(glyph, in: face))
                XCTAssertNotNil(try resources.outline(page.glyphs[1].id, in: face))
                let image = try resources.bitmap(glyph, in: face, pixelsPerEm: 20)
                XCTAssertEqual(image.bytes, expected, "format \(kind)")
                XCTAssertEqual(image.emBounds.size.width, 0.375)
                XCTAssertEqual(image.emBounds.origin.y, -0.25)
            }
            XCTAssertThrowsError(try program(fixture(body, font: ebdtFont(1, depth: 1, bits: [0x80]))))
            XCTAssertThrowsError(try program(fixture(body, font: ebdtFont(2, depth: 3, bits: [0xff]))))
            XCTAssertThrowsError(try program(fixture(body, font: ebdtFont(9, depth: 1, bits: [255, 255], component: 36))))
            let hybrid = try ebdtFont(1, depth: 1, bits: [255, 255], removeOutline: false)
            XCTAssertTrue(try program(fixture(body, font: hybrid)).resources.images.isEmpty)
        }

        @MainActor func testRawCBDT() async throws {
            let body = "0 0 1 rg BT /F 24 Tf 20 30 Td (AB) Tj ET"
            let bgra: [UInt8] = [20, 40, 100, 128]
            let bits = Array(repeating: bgra, count: 6).flatMap { $0 }
            let rgba: [UInt8] = [100, 40, 20, 128]
            func sample(_ format: Int, _ data: [UInt8], depth: UInt8 = 32) throws -> Data {
                fixture(body, font: try ebdtFont(format, depth: depth, bits: data, removeOutline: false, cbdt: true))
            }
            for format in [1, 2, 5, 6, 7, 8, 9] {
                let page = try program(sample(format, bits))
                let fonts = try XCTUnwrap(page.resources.fonts)
                let face = try XCTUnwrap(fonts.fonts.first)
                let image = try fonts.bitmap(page.glyphs[0].id, in: face, pixelsPerEm: 24)
                XCTAssertEqual(image.format, .premultipliedSRGBA8)
                let first = format >= 8 ? [UInt8](repeating: 0, count: 4) : rgba
                let row = first + rgba + rgba
                XCTAssertEqual(image.bytes, row + row)
                XCTAssertNil(try fonts.outline(page.glyphs[0].id, in: face))
                XCTAssertNotNil(try fonts.outline(page.glyphs[1].id, in: face))
            }
            XCTAssertThrowsError(try program(sample(1, Array(bits.dropLast()))))
            XCTAssertThrowsError(try program(sample(6, [UInt8](repeating: 255, count: 23) + [0])))
            let red = Array(repeating: [UInt8](arrayLiteral: 0, 0, 255, 255), count: 6).flatMap { $0 }
            let source = try sample(5, red)
            let coverage = try sample(1, [0xe0, 0xe0], depth: 1)
            func pixel(_ data: Data) async throws -> [UInt8] {
                let page = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 160)
                let bytes = try XCTUnwrap(page.dataProvider?.data) as Data
                let start = (70 - 33) * 2 * page.bytesPerRow + (24 - 8) * 8
                return Array(bytes[start..<(start + 4)])
            }
            let colored = try await pixel(source)
            let tinted = try await pixel(coverage)
            XCTAssertEqual(colored, [0, 0, 255, 255])
            XCTAssertEqual(tinted, [255, 0, 0, 255])
            let editor = try PDFEditingDocument(data: source)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.replaceBodyText([(XCTUnwrap(runs.first), "BA")])
            let saved = await editor.data
            let hits = try await PDFReadingDocument(data: saved).find("BA")
            XCTAssertEqual(hits.count, 1)
            let erased = try PDFRedactedCopy(source: source, pageCount: 1,
                regions: [1: [CGRect(x: 24, y: 33, width: 1, height: 1)]], style: .erase).data
            let blank = try await pixel(erased)
            XCTAssertEqual(blank, [255, 255, 255, 255])
            XCTAssertTrue(try program(erased).resources.images.isEmpty)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("raw-cbdt-edited.pdf"))
                try erased.write(to: URL(fileURLWithPath: dir).appendingPathComponent("raw-cbdt-erased.pdf"))
            }
        }

        @MainActor func testLegacyBitmapTablesRoundTrip() async throws {
            let body = "0 0 1 rg BT /F 24 Tf 20 30 Td (AB) Tj ET"
            func sample(_ legacy: Bool) throws -> Data {
                fixture(body, font: try ebdtFont(9, depth: 1, bits: [0xa0, 0x40], legacy: legacy))
            }
            func pixels(_ data: Data) async throws -> Data {
                let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
                return try XCTUnwrap(image.dataProvider?.data) as Data
            }
            func edited(_ data: Data) async throws -> Data {
                let editor = try PDFEditingDocument(data: data)
                let runs = try await editor.bodyRuns(page: 1)
                XCTAssertEqual(runs.map(\.text), ["AB"])
                try await editor.replaceBodyText([(XCTUnwrap(runs.first), "BA")])
                return await editor.data
            }
            let legacy = try sample(true)
            let standard = try sample(false)
            let page = try program(legacy)
            let fonts = try XCTUnwrap(page.resources.fonts)
            let face = try XCTUnwrap(fonts.fonts.first)
            let mask = try fonts.bitmap(page.glyphs[0].id, in: face, pixelsPerEm: 24)
            XCTAssertEqual(mask.bytes, [0, 255, 0, 0, 0, 255])
            XCTAssertNotNil(try fonts.outline(page.glyphs[1].id, in: face))
            let saved = try await edited(legacy)
            let reference = try await edited(standard)
            let reopened = try PDFReadingDocument(data: saved)
            let hits = try await reopened.find("BA")
            XCTAssertEqual(hits.count, 1)
            func erase(_ data: Data) throws -> Data {
                try PDFRedactedCopy(source: data, pageCount: 1,
                    regions: [1: [CGRect(x: 24, y: 34, width: 1, height: 1)]], style: .erase).data
            }
            let erased = try erase(legacy)
            XCTAssertTrue(try program(erased).resources.images.isEmpty)
            for (a, b) in [(legacy, standard), (saved, reference), (erased, try erase(standard))] {
                let actual = try await pixels(a)
                let expected = try await pixels(b)
                XCTAssertEqual(actual, expected)
            }
            var broken = try ebdtFont(1, depth: 1, bits: [255, 255], legacy: true)
            let tag = try XCTUnwrap(broken.prefix(1024).range(of: Data("bdat".utf8)))
            broken.replaceSubrange(tag, with: "EBDT".utf8)
            XCTAssertThrowsError(try program(fixture(body, font: broken)))
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("bloc-edited.pdf"))
                try erased.write(to: URL(fileURLWithPath: dir).appendingPathComponent("bloc-erased.pdf"))
            }
        }

        @MainActor func testEBDTInkClipAndRedaction() async throws {
            let font = try ebdtFont(1, depth: 1, bits: [0xe0, 0xe0])
            let source = fixture("""
                1 0 0 rg BT /F 32 Tf 20 30 Td (A) Tj ET
                0 0 1 rg BT /F 32 Tf 50 30 Td (A) Tj ET
                """, font: font)
            XCTAssertEqual(try program(source).resources.images.count, 2)
            func pixel(_ data: Data, _ x: Int) async throws -> [UInt8] {
                let page = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 160)
                let bytes = try XCTUnwrap(page.dataProvider?.data) as Data
                let start = (70 - 34) * 2 * page.bytesPerRow + (x - 8) * 8
                return Array(bytes[start..<(start + 4)])
            }
            let copy = try PDFRedactedCopy(source: source, pageCount: 1,
                regions: [1: [CGRect(x: 75, y: 50, width: 1, height: 1)]], style: .erase).data
            for data in [source, copy] {
                let left = try await pixel(data, 26)
                let right = try await pixel(data, 56)
                XCTAssertEqual(left, [0, 0, 255, 255])
                XCTAssertEqual(right, [255, 0, 0, 255])
            }
            let clipped = fixture("BT /F 32 Tf 7 Tr 20 30 Td (A) Tj ET 0 1 0 rg 8 10 80 60 re f", font: font)
            let green = try await pixel(clipped, 26)
            let white = try await pixel(clipped, 56)
            XCTAssertEqual(green, [0, 255, 0, 255])
            XCTAssertEqual(white, [255, 255, 255, 255])
            let erased = try PDFRedactedCopy(source: source, pageCount: 1,
                regions: [1: [CGRect(x: 25, y: 33, width: 1, height: 1)]], style: .erase).data
            let blank = try await pixel(erased, 26)
            XCTAssertEqual(blank, [255, 255, 255, 255])
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try copy.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ebdt-ink.pdf"))
                try erased.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ebdt-erased.pdf"))
            }
        }

        // At 8 and 32 ppem only the preceding glyph has a bitmap. At
        // 16 ppem A has an image whose metrics differ from its glyf outline.
        private func installCBDT(_ font: inout Data, end: Int, index: Int, png: Data) {
            func word(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) } }
            func half(_ n: Int) -> Data { word(n).suffix(2) }
            let big = Data([16, 16, 0, 16, 16, 0, 0, 16])
            let format = [0, 17, 19, 18, 17, 19][index]
            var bitmap = word(0x30000)
            var location = word(0x30000) + word(3)
            var subtables = Data()
            for size in [8, 16, 32] {
                let gid = size == 16 ? 36 : 35
                var image = Data(big.prefix(format == 17 ? 5 : format == 18 ? 8 : 0))
                image += word(png.count) + png
                var sub = half(gid) + half(gid) + word(8)
                sub += half(index) + half(format) + word(bitmap.count)
                switch index {
                case 1: sub += word(0) + word(image.count)
                case 2: sub += word(image.count) + big
                case 3: sub += half(0) + half(image.count)
                case 4:
                    sub += word(1) + half(gid) + half(0)
                    sub += half(0xffff) + half(image.count)
                default:
                    sub += word(image.count) + big + word(1)
                    sub += half(gid) + half(0)
                }
                location += word(8 + 3 * 48 + subtables.count) + word(sub.count)
                location += word(1) + word(0) + Data(repeating: 0, count: 24)
                location += half(gid) + half(gid) + Data([UInt8(size), UInt8(size), 32, 1])
                subtables += sub
                bitmap += image
            }
            location += subtables
            var records = stride(from: 12, to: end, by: 16).map { Data(font[$0..<($0 + 16)]) }
            records.removeAll { ["DSIG", "LTSH"].contains(String(decoding: $0.prefix(4), as: UTF8.self)) }
            for (name, table) in [("CBDT", bitmap), ("CBLC", location)] {
                while font.count % 4 != 0 { font.append(0) }
                records.append(Data(name.utf8) + word(0) + word(font.count) + word(table.count))
                font += table
            }
            font.replaceSubrange(12..<end, with: records.sorted { $0.lexicographicallyPrecedes($1) }.joined())
        }

        @MainActor private func checkBitmapGlyphs(_ kind: String) async throws {
            // Replace the test font's signature table with a red 16-pixel strike for A.
            var font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
            func read(_ offset: Int, _ size: Int) -> Int {
                font[offset..<(offset + size)].reduce(0) { $0 * 256 + Int($1) }
            }
            func word(_ n: Int) -> [UInt8] {
                withUnsafeBytes(of: UInt32(n).bigEndian) { Array($0) }
            }
            let end = 12 + 16 * read(4, 2)
            let tables = stride(from: 12, to: end, by: 16)
            let maxp = try XCTUnwrap(tables.first { read($0, 4) == 0x6D617870 })
            let count = read(read(maxp + 8, 4) + 4, 2)
            // Same red strike as an Adam7 one-bit indexed PNG and a non-interlaced RGBA PNG.
            let png = try XCTUnwrap(Data(base64Encoded: kind == "-indexed" ?
                "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQAQMAAAFSOl20AAAABlBMVEUAAP//AADF+ovTAAAAFElEQVR4nGM4wACBH5Dgf1wQOwIAXdAkhS6QfOUAAAAASUVORK5CYII=" :
                "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAAAGUlEQVR4nGP4z8DwnxLMMGrAqAGjBgwXAwAwxP4QHCfkAAAAAABJRU5ErkJggg=="))
            // Solid red JPEG and deflated RGB TIFF. The latter is referenced
            // through a dupe record, leaving B as a vector glyph.
            let jpeg = try XCTUnwrap(Data(base64Encoded:
                "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/2wBDAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAARCAAQABADASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAn/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAAAAAACQr/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCL4Ap1/D//2Q=="))
            let tiff = try XCTUnwrap(Data(base64Encoded:
                "SUkqAAgAAAAKAAABAwABAAAAEAAAAAEBAwABAAAAEAAAAAIBAwADAAAAhgAAAAMBAwABAAAACAAAAAYBAwABAAAAAgAAABEBBAABAAAAjAAAABUBAwABAAAAAwAAABYBBAABAAAAEAAAABcBBAABAAAAEQAAABwBAwABAAAAAQAAAAAAAAAIAAgACAB4nPvPwPB/FI2ikYoAGAD/AQ=="))
            let tag = kind == "-jpeg" ? "jpg " : kind == "-tiff" ? "tiff" : "png "
            let raster = tag == "tiff" ? tiff : tag == "jpg " ? jpeg : png
            let first = tag == "tiff" ? 35 : 36
            if kind.hasPrefix("-cbdt") {
                installCBDT(&font, end: end, index: try XCTUnwrap(kind.last?.wholeNumberValue), png: png)
            } else {
                var sbix = Data([0,1,0,1, 0,0,0,1, 0,0,0,12, 0,16,0,72])
                for i in 0...count {
                    let offset = (i <= first ? 0 : 8 + raster.count) + (first == 35 && i > 36 ? 10 : 0)
                    sbix += word(4 + 4 * (count + 1) + offset)
                }
                sbix += word(0) + Array(tag.utf8)
                sbix += raster
                if first == 35 { sbix += word(0) + Array("dupe".utf8) + [0, 35] }
                if first == 36 {
                    // At 12 and 32 ppem only C exists. A must use the 16 ppem
                    // record even when the font's largest strike has no A.
                    let middle = Data(sbix.dropFirst(12))
                    var sparse = middle
                    sparse[1] = 12
                    let slot = 4 + 4 * 37
                    let base = word(4 + 4 * (count + 1))
                    sparse.replaceSubrange(slot..<(slot + 8), with: base + base)
                    sbix = Data([0,1,0,1, 0,0,0,3, 0,0,0,20])
                    sbix += word(20 + sparse.count)
                    sbix += word(20 + sparse.count + middle.count)
                    sbix += sparse + middle
                    sparse[1] = 32
                    sbix += sparse
                }
                if first == 35 {
                    // Two additional sizes. At 2 ppem the duplicate references itself.
                    let large = Data(sbix.dropFirst(12))
                    var small = large
                    small[1] = 8
                    let origin = 4 + 4 * (count + 1)
                    small.replaceSubrange(origin..<(origin + 4), with: [255, 254, 0, 1])
                    var cycle = small
                    cycle[1] = 2
                    cycle[cycle.count - 1] = 36
                    sbix = Data([0,1,0,1, 0,0,0,3, 0,0,0,20])
                    sbix += word(20 + cycle.count)
                    sbix += word(20 + cycle.count + small.count)
                    sbix += cycle + small + large
                }
                XCTAssertEqual(read(12, 4), 0x44534947)
                let record = Array("sbix".utf8) + word(0) + word(font.count) + word(sbix.count)
                font.replaceSubrange(12..<end, with: font[28..<end] + Data(record))
                font += sbix
            }
            if kind == "-cbdt1" {
                let directory = try XCTUnwrap(tables.first { read($0, 4) == 0x43424454 })
                let record = read(directory + 8, 4) + 4 + 9 + png.count
                var adjusted = font
                adjusted[record + 2] = 254
                adjusted[record + 3] = 14
                let parsed = try program(fixture("BT /F 16 Tf (A) Tj ET", font: adjusted))
                let resources = try XCTUnwrap(parsed.resources.fonts)
                let image = try resources.bitmap(XCTUnwrap(parsed.glyphs.first).id,
                                                 in: XCTUnwrap(resources.fonts.first), pixelsPerEm: 16)
                XCTAssertEqual(image.emBounds.origin.x, -0.125)
                XCTAssertEqual(image.emBounds.origin.y, -0.875)
                adjusted[record + 5] = 255 // PNG length extends past the selected record.
                XCTAssertThrowsError(try program(fixture("BT /F 16 Tf (A) Tj ET", font: adjusted)))
            }
            if kind == "" || kind == "-cbdt1" {
                // A has just one 16 ppem image. Reusing it at different scales
                // must neither consume multiple image slots nor cap the geometry.
                let mixed = fixture("BT /F 12 Tf 12 30 Td (A) Tj /F 24 Tf (A) Tj /F 32 Tf (A) Tj ET", font: font)
                XCTAssertEqual(try program(mixed).resources.images.count, 1)
                let huge = fixture("BT /F 20000 Tf -18000 -18000 Td (A) Tj ET", font: font)
                XCTAssertEqual(try program(huge).resources.images.count, 1)
                let rendered = try await PDFMetalDocument(data: huge).pageImage(page: 1, width: 160)
                let bytes = try XCTUnwrap(rendered.dataProvider?.data) as Data
                let center = (rendered.height / 2) * rendered.bytesPerRow + (rendered.width / 2) * 4
                XCTAssertEqual(Array(bytes[center..<(center + 4)]), [0, 0, 255, 255])
            }
            for cid in [false, true] {
                let text = cid ? "<00240025>" : "(AB)"
                let data = fixture("BT /F 16 Tf 20 30 Td \(text) Tj ET", font: font, cid: cid)
                let parsed = try program(data)
                let fonts = try XCTUnwrap(parsed.resources.fonts)
                let face = try XCTUnwrap(fonts.fonts.first)
                XCTAssertNil(try fonts.outline(parsed.glyphs[0].id, in: face))
                XCTAssertNotNil(try fonts.outline(parsed.glyphs[1].id, in: face))
                let image = try fonts.bitmap(parsed.glyphs[0].id, in: face, pixelsPerEm: 16)
                XCTAssertEqual(image.width, 16)
                XCTAssertEqual(image.emBounds.size.width, 1)
                XCTAssertEqual(image.emBounds.origin.y, -1)
                if first == 36 {
                    for size in [10.0, 12, 24, 32, 48] {
                        let fallback = try fonts.bitmap(parsed.glyphs[0].id, in: face, pixelsPerEm: size)
                        XCTAssertEqual(fallback.emBounds, image.emBounds)
                        XCTAssertEqual(fallback.bytes, image.bytes)
                    }
                }
                if first == 35 {
                    let id = parsed.glyphs[0].id
                    let small = try fonts.bitmap(id, in: face, pixelsPerEm: 6)
                    XCTAssertEqual(small.emBounds.origin.x, -0.25)
                    XCTAssertEqual(small.emBounds.origin.y, -17.0 / 8)
                    XCTAssertEqual(small.emBounds.size.width, 2)
                    XCTAssertEqual(try fonts.bitmap(id, in: face, pixelsPerEm: 48).emBounds.size.width, 1)
                    XCTAssertThrowsError(try fonts.bitmap(id, in: face, pixelsPerEm: 2))
                }
                let outside = CGRect(x: 68, y: 50, width: 2, height: 2)
                let hit = CGRect(x: 22, y: 36, width: 1, height: 1)
                func redact(_ source: Data, _ mark: CGRect) throws -> Data {
                    try PDFRedactedCopy(source: source, pageCount: 1, regions: [1: [mark]], style: .erase).data
                }
                func counts(_ source: Data) async throws -> (red: Int, black: Int, blue: Int) {
                    let page = try await PDFMetalDocument(data: source).pageImage(page: 1, width: 160)
                    let pixels = try XCTUnwrap(page.dataProvider?.data) as Data
                    var red = 0, black = 0, blue = 0
                    for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 1] < 80 {
                        if pixels[i] < 80 && pixels[i + 2] > 180 { red += 1 }
                        if pixels[i] < 80 && pixels[i + 2] < 80 { black += 1 }
                        if pixels[i] > 180 && pixels[i + 2] < 80 { blue += 1 }
                    }
                    return (red, black, blue)
                }
                let kept = try redact(data, outside)
                let removed = try redact(data, hit)
                XCTAssertEqual(try program(kept).resources.images.count, 1)
                XCTAssertTrue(try program(removed).resources.images.isEmpty)
                let color = try await counts(kept)
                let neighbor = try await counts(removed)
                XCTAssertGreaterThan(color.red, 100)
                XCTAssertEqual(neighbor.red, 0)
                XCTAssertGreaterThan(neighbor.black, 5)
                if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    let stem = (cid ? "cid" : "simple") + kind
                    try kept.write(to: URL(fileURLWithPath: dir).appendingPathComponent("strike-\(stem)-kept.pdf"))
                    try removed.write(to: URL(fileURLWithPath: dir).appendingPathComponent("strike-\(stem)-removed.pdf"))
                }
                let a = cid ? "<0024>" : "(A)"
                if kind.isEmpty {
                    let hidden = fixture("""
                        BT /F 16 Tf 6 Tr 20 30 Td /OC /Hide BDC \(a) Tj EMC ET
                        0 g 8 10 80 60 re f
                        """, annotation: "/Resources << /Font << /F 6 0 R >> /Properties << /Hide 10 0 R >> >>",
                        font: font, cid: cid, catalog: "/OCProperties << /OCGs [10 0 R] /D << /BaseState /OFF >> >>",
                        extraObjects: ["<< /Type /OCG /Name (Clip) >>"])
                    let scene = try program(hidden)
                    XCTAssertTrue(scene.glyphs.isEmpty)
                    XCTAssertNotNil(scene.textClips.values.first?.first?.bitmapBounds)
                    let shown = try await counts(hidden)
                    XCTAssertEqual(shown.red, 0)
                    XCTAssertGreaterThan(shown.black, 500)
                    let erased = try await counts(redact(hidden, hit))
                    XCTAssertEqual(erased.black, 0)
                }
                for mode in [1, 2, 4, 5, 6, 7] {
                    let source = fixture("""
                        q 2 w BT /F 16 Tf \(mode) Tr 20 30 Td \(a) Tj ET
                        \(mode >= 4 ? "0 0 1 rg 8 10 80 60 re f" : "") Q
                        """, font: font, cid: cid)
                    let stroke = [1, 2, 5, 6].contains(mode)
                    let edge = CGRect(x: 19.2, y: 36, width: 0.25, height: 1)
                    for page in [source, try redact(source, outside)] {
                        let ink = try await counts(page)
                        XCTAssertEqual(ink.blue > 500, mode >= 4)
                        XCTAssertEqual(ink.red > 500, mode == 2)
                        XCTAssertEqual(ink.black > 25, stroke)
                    }
                    let blank = try redact(source, stroke ? edge : hit)
                    XCTAssertTrue(try program(blank).resources.images.isEmpty)
                    let ink = try await counts(blank)
                    XCTAssertEqual(ink.red + ink.blue + ink.black, 0, "mode \(mode)")
                }
                func maskPage(_ mode: String, _ body: String) -> Data {
                    fixture("q /M gs 0 g 8 10 80 60 re f Q",
                        annotation: "/Resources << /ExtGState << /M << /SMask << /S /\(mode) /G 10 0 R >> >> >> >>",
                        font: font, cid: cid, extraObjects: ["""
                        << /Type /XObject /Subtype /Form /BBox [8 10 88 70] /Length \(body.utf8.count)
                        /Resources << /Font << /F 6 0 R >> >>
                        /Group << /S /Transparency /I true /CS /DeviceRGB >> >>
                        stream
                        \(body)
                        endstream
                        """])
                }
                for mode in ["Alpha", "Luminosity"] {
                    let backdrop = mode == "Luminosity" ? "1 g 8 10 80 60 re f" : ""
                    let body = "\(backdrop) 2 w BT /F 16 Tf 2 Tr 20 30 Td \(a) Tj ET"
                    let source = maskPage(mode, body)
                    let masked = try program(source)
                    XCTAssertTrue(masked.procedureRanges.isEmpty)
                    XCTAssertEqual(masked.masks.first?.procedureRanges.count, 1)
                    // A cut only touching the stroke must also discard the image.
                    for (label, cut) in [("kept", outside), ("edge", CGRect(x: 19.2, y: 36, width: 0.25, height: 1)),
                                         ("hit", hit)] {
                        let clean = try redact(source, cut)
                        let scene = try program(clean)
                        XCTAssertTrue(scene.masks.isEmpty && scene.resources.images.isEmpty && scene.glyphs.isEmpty)
                        let page = try await PDFMetalDocument(data: clean).pageImage(page: 1, width: 160)
                        let pixels = try XCTUnwrap(page.dataProvider?.data) as Data
                        func value(_ x: Int) -> Int { Int(pixels[((70 - 36) * 320 + (x - 8) * 2) * 4]) }
                        let center = mode == "Alpha" ? 0 : 179
                        XCTAssertEqual(value(29), label == "kept" ? center : 255, accuracy: 2)
                        XCTAssertEqual(value(44), mode == "Alpha" ? 255 : 0)
                        if cid, kind.isEmpty, let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                            try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mask-strike-\(mode)-\(label).pdf"))
                        }
                    }
                }
                let clip = "BT /F 16 Tf 7 Tr 20 30 Td \(a) Tj ET 8 10 80 60 re f"
                let clipped = maskPage("Alpha", clip)
                let clipScene = try program(clipped)
                XCTAssertTrue(clipScene.textClips.isEmpty)
                XCTAssertEqual(clipScene.masks.first?.textClips.values.first?.count, 1)
                let keptClip = try await counts(redact(clipped, outside))
                let cutClip = try await counts(redact(clipped, hit))
                XCTAssertGreaterThan(keptClip.black, 500)
                XCTAssertEqual(cutClip.black, 0)
                let renderer = try PDFMetalDocument(data: data)
                for width: CGFloat in [160, 1440] {
                    let rendered = try await renderer.pageImage(page: 1, width: width)
                    let pixels = try XCTUnwrap(rendered.dataProvider?.data) as Data
                    var red = 0, black = 0
                    for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i] < 80 && pixels[i + 1] < 80 {
                        if pixels[i + 2] > 180 { red += 1 } else if pixels[i + 2] < 80 { black += 1 }
                    }
                    XCTAssertGreaterThan(red, 100)
                    XCTAssertGreaterThan(black, 5)
                }
            }
        }

        func testCIDBatchMatchesSerialGlyphsAcrossChunksAndCacheHits() throws {
            let url = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")
            guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Arial fixture unavailable") }
            let codes = (1...300).map { String(format: "%04X", $0) }.joined()
            let data = fixture("BT /F 10 Tf 10 40 Td <\(codes)\(codes)> Tj 3 Tr <0024> Tj ET",
                               font: try Data(contentsOf: url), cid: true)
            let pdf = try PDFDocumentRef(data: data)
            let page = try XCTUnwrap(pdf.page(at: 1))
            let geometry = try PageGeometry(page)
            let reference = try PageProgram(page: page, geometry: geometry)
            let cache = PageFontCache()
            func drawn(_ program: PageProgram) -> [UInt32] {
                program.commands.flatMap { command -> [UInt32] in
                    guard case .text(let run, _) = command else { return [] }
                    return run.glyphs.map { $0.id.value }
                }
            }
            XCTAssertEqual(reference.glyphs.count, 601)
            XCTAssertFalse(drawn(reference).isEmpty)
            for _ in 0..<2 {
                let page = try PageProgram(page: page, geometry: geometry, cache: cache, pixels: geometry.size)
                XCTAssertEqual(page.glyphs.map(\.code), reference.glyphs.map(\.code))
                XCTAssertEqual(page.glyphs.map(\.transform), reference.glyphs.map(\.transform))
                XCTAssertEqual(drawn(page), drawn(reference))
            }
        }

        func testFontAdmissionPreservesRecentlyUsedFaces() throws {
            let url = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")
            guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Arial fixture unavailable") }
            let subset = "<< /Subtype /TrueType /Encoding /WinAnsiEncoding /FirstChar 65 /Widths [600] "
                + "/FontDescriptor << /FontFile2 7 0 R >> >>"
            let faces = (0...8).map { "/Subset\($0) \(subset)" }.joined(separator: " ")
            let data = fixture("", annotation: faces, font: try Data(contentsOf: url))
            let doc = try PDFDocumentRef(data: data)
            let page = try XCTUnwrap(doc.page(at: 1))
            let dictionary = ResourceDict.stored(page.dictionary)
            let cache = PageFontCache()
            func load(_ index: Int) throws -> PageFont {
                try cache.load(XCTUnwrap(dict(dictionary, "Subset\(index)")), page: .stored(page))
            }
            let first = try load(0)
            let second = try load(1)
            for i in 2...7 { _ = try load(i) }
            XCTAssertTrue(try load(0) === first)
            _ = try load(8)
            XCTAssertTrue(try load(0) === first)
            XCTAssertFalse(try load(1) === second)
        }

        func testEmbeddedAdvancesAndInvisibleText() throws {
            let url = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")
            guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Arial fixture unavailable") }
            let doc = try program(
                fixture("BT /F 10 Tf 12 30 Td [(A) 100 (B)] TJ 3 Tr (A) Tj ET", font: try Data(contentsOf: url)))
            XCTAssertEqual(doc.glyphs.map(\.code), [65, 66, 65])
            XCTAssertEqual(doc.glyphs.map(\.visible), [true, true, false])
            XCTAssertEqual(doc.glyphs[1].transform.tx, 9, accuracy: 1e-9)
            XCTAssertEqual(doc.glyphs[2].transform.tx, 15.5, accuracy: 1e-9)
            XCTAssertEqual(doc.commands.count, 1)
        }
        func testDeviceOriginsDoNotChangePDFPositionsOrMergeFaces() throws {
            let url = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")
            guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Arial fixture unavailable") }
            let data = fixture(
                "BT /F 10 Tf 12.43 30.22 Td [(A) 100 (B)] TJ /G 10 Tf (A) Tj 0 1 -1 0 30.22 30.33 Tm (A) Tj ET",
                font: try Data(contentsOf: url))
            let pdf = try PDFDocumentRef(data: data)
            let page = try XCTUnwrap(pdf.page(at: 1))
            let geometry = try PageGeometry(page)
            let cache = PageFontCache()
            for scale: CGFloat in [1, 2] {
                let doc = try PageProgram(
                    page: page, geometry: geometry, cache: cache, pixels: CGSize(width: 80 * scale, height: 60 * scale))
                let runs = doc.commands.compactMap { command in
                    if case .text(let run, _) = command { return run }
                    return nil
                }
                XCTAssertEqual(runs.count, 3)
                XCTAssertNotEqual(runs[0].font, runs[1].font)
                XCTAssertEqual(runs[0].glyphs[0].position.x, 4.25, accuracy: 1e-8)
                XCTAssertEqual(runs[0].glyphs[0].position.y, 40, accuracy: 1e-8)
                XCTAssertEqual(doc.glyphs[1].transform.tx, 9.43, accuracy: 1e-8)
                XCTAssertEqual(doc.glyphs[1].transform.ty, 39.78, accuracy: 1e-8)
                XCTAssertEqual(runs[2].glyphs[0].position.x, 22.22, accuracy: 1e-8)
                XCTAssertEqual(runs[2].glyphs[0].position.y, 39.67, accuracy: 1e-8)
            }
        }

        @MainActor func testGlyphAtlasReuseAndTilePhase() async throws {
            let url = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")
            guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("Arial fixture unavailable") }
            let data = fixture("BT /F 13 Tf 12.62 31.4 Td (ABABABAB) Tj ET", font: try Data(contentsOf: url))
            let pdf = try PDFMetalDocument(data: data)
            func read(_ tile: PDFReplayTile) -> [UInt8] {
                let t = tile.texture
                var pixels = [UInt8](repeating: 0, count: t.width * t.height * 4)
                t.getBytes(
                    &pixels, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
                return pixels
            }
            for size in [CGSize(width: 80, height: 60), CGSize(width: 160, height: 120), CGSize(width: 80, height: 60)]
            {
                let whole = try await pdf.render(page: 1, pixels: size)
                let again = try await pdf.render(page: 1, pixels: size)
                XCTAssertFalse(whole.texture === again.texture)
                let pixels = read(whole)
                XCTAssertEqual(pixels, read(again))
                XCTAssertTrue(pixels.contains(where: { $0 < 128 }))
                let tile = try await pdf.render(
                    page: 1, pixels: size, region: CGRect(x: 13, y: 24, width: 50, height: 35))
                let clipped = read(tile)
                for y in 0..<35 {
                    let start = 4 * ((y + 24) * Int(size.width) + 13)
                    XCTAssertEqual(Array(clipped[y * 200..<y * 200 + 200]), Array(pixels[start..<start + 200]))
                }
            }
        }
    #endif

    func testSourceImageAndMaskRejection() throws {
        let doc = try program(fixture("/Fm Do", form: "/Im Do"))
        XCTAssertEqual(doc.resources.images.values.first?.format, .premultipliedRGBA8)
        XCTAssertEqual(doc.resources.images.values.first?.bytes, [0, 0, 0, 255, 255, 255, 255, 255])
        let inverted = try program(fixture("/Im Do", mask: "/Decode [1 0]"))
        XCTAssertEqual(inverted.resources.images.values.first?.bytes, [255, 255, 255, 255, 0, 0, 0, 255])
        let rgb = try program(fixture("/Im Do", rgb: true))
        XCTAssertEqual(rgb.resources.images.values.first?.bytes, [18, 52, 86, 255, 171, 205, 239, 255])
        XCTAssertTrue(
            doc.commands.contains {
                if case .image = $0 { return true }
                return false
            })
        XCTAssertThrowsError(try program(fixture("1 g /Im Do", mask: "/SMask 8 0 R"))) { error in
            XCTAssertTrue(String(describing: error).contains("#2 Do"))
        }
    }

    func testBoxRotation() throws {
        for angle in [0, 90, 180, 270] {
            let g = try program(fixture("q Q", rotation: angle)).geometry
            XCTAssertEqual(g.size, angle % 180 == 0 ? CGSize(width: 80, height: 60) : CGSize(width: 60, height: 80))
            let box = CGRect(x: 8, y: 10, width: 80, height: 60).applying(g.userToPage)
            XCTAssertEqual(box.minX, 0, accuracy: 1e-6)
            XCTAssertEqual(box.minY, 0, accuracy: 1e-6)
            XCTAssertEqual(box.width, g.size.width, accuracy: 1e-6)
        }
    }

    func testMarkedContentAndAppearance() throws {
        let doc = try program(
            fixture(
                "/Span << /MCID 4 /ActualText <FEFF4E00> >> BDC /Artifact BMC EMC EMC",
                form: "0 0 10 10 re f",
                annotation: "/Annots [<< /Subtype /Stamp /Rect [10 20 30 40] /AP << /N 5 0 R >> >>]"))
        XCTAssertEqual(doc.spans.count, 2)
        XCTAssertEqual(doc.spans[0].mcid, 4)
        XCTAssertEqual(doc.spans[0].actualText, Data([254, 255, 78, 0]))
        XCTAssertTrue(
            doc.commands.contains {
                if case .path = $0 { return true }
                return false
            })
        XCTAssertThrowsError(try program(fixture("/OC <<>> BDC EMC")))
        XCTAssertThrowsError(try program(fixture("", annotation: "/Annots [<< /Subtype /Widget >>]")))
    }

    private func layered(_ body: String, config: String = "/OFF [11 0 R]", membership: String = "",
                         image: Int = 11, form: Int = 11, first: String = "", second: String = "") -> Data {
        let drawing = "12 18 6 7 re f"
        return fixture(body, annotation: """
            /Resources << /Font << /F 6 0 R >> /XObject << /Im 8 0 R /Fm 13 0 R >>
            /Properties << /Show 10 0 R /Hide 11 0 R /Both 12 0 R >> >>
            """, mask: "/OC \(image) 0 R",
            catalog: "/OCProperties << /OCGs [10 0 R 11 0 R] /D << \(config) >> >>",
            baseFont: "Courier", extraObjects: [
                "<< /Type /OCG /Name (Layer) \(first) >>", "<< /Type /OCG /Name (Layer) \(second) >>",
                "<< /Type /OCMD /OCGs [10 0 R 11 0 R] \(membership) >>",
                """
                << /Type /XObject /Subtype /Form /BBox [0 0 96 80] /OC \(form) 0 R /Length \(drawing.utf8.count) >>
                stream
                \(drawing)
                endstream
                """
            ])
    }

    @MainActor func testOptionalContentPreservesStateAndEditing() async throws {
        let source = layered("""
            /OC /Hide BDC 1 0 0 rg /OC /Show BDC 10 12 50 50 re f EMC EMC
            16 20 10 8 re f
            BT /F 10 Tf 14 40 Td /OC /Hide BDC [(HIDE) 100] TJ EMC /OC /Show BDC (ABC) Tj EMC ET
            /Fm Do q 30 0 0 10 15 14 cm /Im Do Q
            /OC /Hide BDC BI /W 1 /H 1 /BPC 8 /CS /G ID X EI EMC
            """)
        func reference(_ text: String) -> Data {
            fixture("1 0 0 rg 16 20 10 8 re f BT /F 10 Tf 37 40 Td (\(text)) Tj ET", baseFont: "Courier")
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let expected = try await pixels(reference("ABC"))
        let actual = try await pixels(source)
        XCTAssertEqual(actual, expected)
        let page = try program(source)
        XCTAssertEqual(page.glyphs.map(\.code), [65, 66, 67])
        XCTAssertEqual(page.glyphs.first?.transform.tx ?? 0, 29, accuracy: 1e-8)
        XCTAssertTrue(page.resources.images.isEmpty)
        XCTAssertEqual(try PDFReadingSnapshot(data: source).text(1).text, "ABC")
        let editor = try PDFEditingDocument(data: source)
        let runs = try await editor.bodyRuns(page: 1)
        let images = try await editor.pageImages(page: 1)
        let objects = try await editor.pageObjects(page: 1)
        XCTAssertEqual(runs.map(\.text), ["ABC"])
        XCTAssertTrue(images.isEmpty)
        XCTAssertEqual(objects.count, 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "CAB")
        let saved = await editor.data
        let edited = try await pixels(saved)
        let changed = try await pixels(reference("CAB"))
        XCTAssertEqual(edited, changed)
        let reader = try PDFReadingDocument(data: saved)
        let hidden = try await reader.find("HIDE")
        let visible = try await reader.find("CAB")
        XCTAssertTrue(hidden.isEmpty)
        XCTAssertEqual(visible.count, 1)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("optional-layers.pdf"))
        }
    }

    private func usageLayers(_ body: String, rotation: Int = 0, annotations: String = "",
                             view: String = "/Event /View /Category [/View] /OCGs [10 0 R 11 0 R 12 0 R]", state: String = "ON") -> Data {
        fixture(body, rotation: rotation, form: "0 0 10 10 re f", annotation: """
            /Resources << /Font << /F 6 0 R >> /Properties << /Screen 10 0 R /Paper 11 0 R /Never 12 0 R >> >>
            \(annotations)
            """, catalog: """
            /OCProperties << /OCGs [10 0 R 11 0 R 12 0 R] /D << /BaseState /OFF /ON [12 0 R]
                /AS [<< \(view) >> << /Event /Print /Category [/Print] /OCGs [10 0 R 11 0 R 12 0 R] >>
                     << /Event /Export /Category [/Export] >>] >> >>
            """, baseFont: "Courier", extraObjects: [
                "<< /Type /OCG /Name (Screen) /Usage << /View << /ViewState /\(state) >> /Print << /PrintState /OFF >> >> >>",
                "<< /Type /OCG /Name (Paper) /Usage << /View << /ViewState /OFF >> /Print << /PrintState /ON >> >> >>",
                "<< /Type /OCG /Name (Never) /Usage << /View << /ViewState /OFF >> /Print << /PrintState /OFF >> >> >>"
            ])
    }

    @MainActor func testLayerUsageViewAndPrintPixels() async throws {
        let body = """
            /OC /Screen BDC 14 20 12 12 re f EMC /OC /Paper BDC 35 20 12 12 re f EMC
            /OC /Never BDC 55 20 12 12 re f EMC
            """
        let marks = """
            /Annots [<< /Subtype /Stamp /Rect [14 40 26 52] /AP << /N 5 0 R >> /F 4 /OC 10 0 R >>
                     << /Subtype /Stamp /Rect [35 40 47 52] /AP << /N 5 0 R >> /F 4 /OC 11 0 R >>]
            """
        func pixels(_ image: CGImage) throws -> Data { try XCTUnwrap(image.dataProvider?.data) as Data }
        for rotation in [0, 90, 180, 270] {
            let source = usageLayers(body, rotation: rotation, annotations: marks)
            let revision = try await ViewerRevision.load(PDFEditingDocument(data: source))
            let screen = try await ViewerRevision.load(PDFEditingDocument(data:
                fixture("14 20 12 12 re f 14 40 12 12 re f", rotation: rotation)))
            let paper = try await ViewerRevision.load(PDFEditingDocument(data:
                fixture("35 20 12 12 re f 35 40 12 12 re f", rotation: rotation)))
            for backend in [PDFReferenceBackend.mvg, .quartz] {
                let width: CGFloat = rotation % 180 == 0 ? 240 : 180
                let view = try await revision.image(1, width: width, backend: backend)
                let printImage = try await revision.image(1, width: width, annotations: .print, backend: backend)
                let expected = try await screen.image(1, width: width, backend: backend)
                let printed = try await paper.image(1, width: width, backend: backend)
                XCTAssertEqual(try pixels(view), try pixels(expected), "\(rotation) \(backend) view")
                XCTAssertEqual(try pixels(printImage), try pixels(printed), "\(rotation) \(backend) print")
                XCTAssertNotEqual(try pixels(view), try pixels(printImage))
            }
            let job = try await capturePrint(revision)
            let printed = try await PDFMetalDocument(data: job).pageImage(page: 1, width: 240)
            let expected = try await paper.image(1, width: 240)
            XCTAssertEqual(try pixels(printed), try pixels(expected))
            XCTAssertNil(job.range(of: Data("/OCProperties".utf8)))
            XCTAssertNil(job.range(of: Data("/Subtype /Image".utf8)))
        }
    }

    @MainActor func testLayerUsageEditAndReopen() async throws {
        let data = usageLayers("""
            BT /F 10 Tf 14 36 Td /OC /Screen BDC (ABC) Tj EMC /OC /Paper BDC (XYZ) Tj EMC
            /OC /Never BDC (HIDE) Tj EMC ET
            """, annotations: """
            /Annots [<< /Subtype /Link /Rect [14 20 40 30] /OC 10 0 R /Border [0 0 0] /Dest [3 0 R /Fit] >>
                     << /Subtype /Link /Rect [14 40 40 50] /OC 11 0 R /Border [0 0 0] /Dest [3 0 R /Fit] >>]
            """)
        let editor = try PDFEditingDocument(data: data)
        let runs = try await editor.bodyRuns(page: 1)
        XCTAssertEqual(runs.map(\.text), ["ABC"])
        try await editor.correct(XCTUnwrap(runs.first), text: "CAB")
        let saved = await editor.data
        let doc = try XCTUnwrap(PDFDocument(data: saved))
        let page = try XCTUnwrap(doc.page(at: 0))
        XCTAssertEqual(page.annotation(at: CGPoint(x: 16, y: 25))?.type, "Link")
        XCTAssertNil(page.annotation(at: CGPoint(x: 16, y: 45)))
        let reader = try PDFReadingDocument(data: saved)
        let items = try await reader.annotations(1)
        XCTAssertEqual(items.map(\.id), [0])
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "CAB")
        let hidden = try await reader.find("XYZ")
        XCTAssertTrue(hidden.isEmpty)
        let raw = try XCTUnwrap(page.pageRef)
        let printProgram = try PageProgram(page: raw, geometry: PageGeometry(raw), cache: PageFontCache(), annotations: .print)
        XCTAssertEqual(printProgram.glyphs.map(\.code), [88, 89, 90])
        XCTAssertEqual(printProgram.glyphs.first?.transform.tx ?? 0, 24, accuracy: 1e-8)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("usage-layers.pdf"))
        }
    }

    #if os(macOS)
    func testNativeCropAndPageTransforms() throws {
        for angle in [0, 90, 180, 270] {
            let data = fixture("", rotation: angle, pageBoxes: "/MediaBox [-60 -20 180 160] /CropBox [-10 15 110 95]")
            let page = try XCTUnwrap(PDFDocumentRef(data: data).page(at: 1))
            let geometry = try PageGeometry(page)
            let box: Rect2D = page.bounds2D(.cropBox)
            let transform: Affine2D = geometry.pageTransform
            XCTAssertEqual(box, geometry.bounds2D)
            XCTAssertEqual(box.applying(transform), Rect2D(origin: .zero, size: geometry.pageSize))
            let origin = box.origin.applying(transform)
            let expected = [0: Point2D(x: 0, y: 80), 90: Point2D(x: 0, y: 0),
                            180: Point2D(x: 120, y: 0), 270: Point2D(x: 80, y: 120)]
            XCTAssertEqual(origin, expected[angle])
            XCTAssertEqual(origin.applying(try GraphicsCore.Geometry64.inverse(transform)), box.origin)
            XCTAssertEqual(page.getBoxRect(.cropBox), CGRect(x: -10, y: 15, width: 120, height: 80))
        }
    }

    func testPageRasterRejectsWrongTileShape() throws {
        let source = fixture("0 g 10 10 20 20 re f")
        XCTAssertThrowsError(try PDFRedactedCopy(source: source, pageCount: 1,
            regions: [1: [CGRect(x: 15, y: 15, width: 5, height: 5)]], style: .blackout,
            resolution: .dpi600, renderBody: { _, grid in
                XCTAssertEqual(grid.annotations, .omitted)
                return try XCTUnwrap(RasterPixels(width: 1, height: 1, bytesPerRow: 4,
                                                  bytes: Data(repeating: 255, count: 4)))
            })) { error in
            XCTAssertTrue(String(describing: error).contains("invalid page raster"))
        }
    }

    private func checkProtectedBitmapPrint(_ source: Data, check: (RasterPixels, PageGeometry) throws -> Void) throws {
        PDFMetalDocument.installPageDrawing()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("layers.pdf")
        try source.write(to: input)
        guard let qpdf = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":")
            .map({ String($0) + "/qpdf" }).first(where: FileManager.default.isExecutableFile(atPath:))
        else { throw XCTSkip("qpdf required to create a protected layer fixture") }
        for permission in ["low", "none"] {
            let url = directory.appendingPathComponent(permission + ".pdf")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: qpdf)
            process.arguments = ["--encrypt", "user", "owner", "256", "--print=" + permission, "--extract=n",
                                 "--modify=none", "--", input.path, url.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            let data = try Data(contentsOf: url)
            let snapshot = try PDFReadingSnapshot(data: data, password: "user")
            let doc = try XCTUnwrap(snapshot.documentRef)
            let page = try XCTUnwrap(doc.page(at: 1))
            defer { XCTAssertNotNil(snapshot.documentRef) }
            XCTAssertTrue(snapshot.isEncrypted)
            XCTAssertFalse(snapshot.allowsCopying)
            XCTAssertThrowsError(try PDFPrintPages.raster(page, dpi: 300))
            XCTAssertThrowsError(try vectorPrintSource(data))
            if permission == "none" {
                XCTAssertThrowsError(try PDFPrintPages.raster(page, dpi: 150))
                continue
            }
            let dpi = protectedPrintDPI(data, matching: doc)
            XCTAssertEqual(dpi, 150)
            let image = try PDFPrintPages.raster(page, dpi: dpi)
            try check(image, PageGeometry(page))
        }
    }

    func testProtectedMetalPrintIncludesOnlyPrintableAppearances() throws {
        PDFMetalDocument.installPageDrawing()
        let source = fixture("0 g 14 20 12 12 re f", form: "0 g 0 0 10 10 re f", annotation: """
            /Annots [<< /Subtype /Stamp /Rect [35 20 47 32] /AP << /N 5 0 R >> /F 4 >>
                     << /Subtype /Stamp /Rect [55 20 67 32] /AP << /N 5 0 R >> /F 0 >>]
            """)
        try checkProtectedBitmapPrint(source) { image, _ in
            XCTAssertEqual(image.width, 166)
            XCTAssertEqual(image.height, 125)
            let bytes = image.bytes
            func sample(_ x: Int) -> UInt8 {
                bytes[44 * image.height / 60 * image.bytesPerRow + (x - 8) * image.width / 80 * 4]
            }
            XCTAssertEqual(sample(20), 0)
            XCTAssertEqual(sample(41), 0)
            XCTAssertEqual(sample(61), 255)
        }
    }

    func testLayerUsageProtectedBitmapPrint() throws {
        PDFMetalDocument.installPageDrawing()
        let source = usageLayers("""
            /OC /Screen BDC 14 20 12 12 re f EMC /OC /Paper BDC 35 20 12 12 re f EMC
            /OC /Never BDC 55 20 12 12 re f EMC
            """, annotations: """
                /Annots [<< /Subtype /Stamp /Rect [35 40 47 52] /AP << /N 5 0 R >> /F 4 /OC 11 0 R >>]
                """)
        try checkProtectedBitmapPrint(source) { image, _ in
            XCTAssertEqual(image.width, 166)
            XCTAssertEqual(image.height, 125)
            let bytes = image.bytes
            func sample(_ x: Int, _ y: Int) -> UInt8 {
                bytes[(70 - y) * image.height / 60 * image.bytesPerRow + (x - 8) * image.width / 80 * 4]
            }
            XCTAssertEqual(sample(20, 26), 255)
            XCTAssertEqual(sample(41, 26), 0)
            XCTAssertEqual(sample(61, 26), 255)
            XCTAssertEqual(sample(41, 46), 0)
        }
    }

    func testProtectedBitmapGradientMasks() throws {
        let shading = "/Opacity gs /Ramp sh"
        let axial = "/ShadingType 2 /Coords [48 20 48 60]"
        let radial = "/ShadingType 3 /Coords [39 34 0 39 34 19]"
        for angle in [0, 90, 180, 270] {
            for geometry in [axial, radial] {
                let source = fixture("""
                    /OC /Print BDC q /M gs 8 10 80 60 re f Q EMC
                    /OC /Screen BDC 1 0 0 rg 8 10 80 60 re f EMC
                    """, rotation: angle, annotation: """
                    /Resources << /Properties << /Print 11 0 R /Screen 12 0 R >>
                    /ExtGState << /M << /SMask << /S /Luminosity /G 10 0 R >> >> >> >>
                    """, catalog: """
                    /OCProperties << /OCGs [11 0 R 12 0 R] /D << /OFF [11 0 R]
                    /AS [<< /Event /Print /Category [/Print] /OCGs [11 0 R 12 0 R] >>] >> >>
                    """, extraObjects: ["""
                    << /Type /XObject /Subtype /Form /BBox [15 14 76 62] /Length \(shading.utf8.count)
                    /Group << /S /Transparency /I true /CS /DeviceRGB >>
                    /Resources << /ExtGState << /Opacity << /ca .6 >> >>
                    /Shading << /Ramp << \(geometry) /ColorSpace /DeviceRGB
                    /Function << /FunctionType 2 /Domain [0 1] /C0 [1 0 0] /C1 [0 1 0] /N 1 >> >> >> >> >>
                    stream
                    \(shading)
                    endstream
                    """, "<< /Type /OCG /Name (Print) /Usage << /Print << /PrintState /ON >> >> >>",
                         "<< /Type /OCG /Name (Screen) /Usage << /Print << /PrintState /OFF >> >> >>"])
                try checkProtectedBitmapPrint(source) { image, page in
                    XCTAssertEqual(image.width, angle % 180 == 0 ? 166 : 125)
                    XCTAssertEqual(image.height, angle % 180 == 0 ? 125 : 166)
                    let bytes = image.bytes
                    for (x, y) in [(39, 24), (39, 34), (39, 48), (51, 34), (39, 56), (11, 40), (39, 16)] {
                        let point = CGPoint(x: x, y: y).applying(page.userToPage)
                        let column = Int(point.x * CGFloat(image.width) / page.size.width)
                        let row = Int(point.y * CGFloat(image.height) / page.size.height)
                        let offset = row * image.bytesPerRow + column * 4
                        let t = geometry == axial ? Double(y - 20) / 40 : hypot(Double(x - 39), Double(y - 34)) / 19
                        let white = x < 15 || t < 0 || t > 1
                        let level = white ? 255 : (1 - 0.6 * (0.30 + 0.29 * t)) * 255
                        for channel in 0..<3 {
                            XCTAssertEqual(Double(bytes[offset + channel]), level, accuracy: 2,
                                           "\(geometry) angle \(angle) x=\(x) y=\(y)")
                        }
                    }
                }
            }
        }
    }
    #endif

    private func zoomLayers(_ range: String = "/max 2") -> Data {
        fixture("""
            /OC /Small BDC BT /F 10 Tf 14 40 Td (LOW) Tj ET EMC
            /OC /Big BDC BT /F 10 Tf 35 40 Td (HIGH) Tj ET EMC
            /OC /Never BDC BT /F 10 Tf 55 40 Td (NEVER) Tj ET EMC
            """, form: "0 0 10 10 re f", annotation: """
            /Resources << /Font << /F 6 0 R >> /Properties << /Small 10 0 R /Big 11 0 R /Never 12 0 R >> >>
            /Annots [<< /Subtype /Stamp /Rect [14 20 26 32] /AP << /N 5 0 R >> /F 4 /OC 10 0 R >>
                     << /Subtype /Stamp /Rect [35 20 47 32] /AP << /N 5 0 R >> /F 4 /OC 11 0 R >>
                     << /Subtype /Stamp /Rect [55 20 67 32] /AP << /N 5 0 R >> /F 4 /OC 12 0 R >>]
            """, catalog: """
            /OCProperties << /OCGs [10 0 R 11 0 R 12 0 R] /D << /AS [
                << /Event /View /Category [/View] /OCGs [12 0 R] >>
                << /Event /View /Category [/Zoom] /OCGs [10 0 R 11 0 R 12 0 R] >>
                << /Event /Print /Category [/Print] /OCGs [10 0 R 11 0 R 12 0 R] >>] >> >>
            """, baseFont: "Courier", extraObjects: [
                "<< /Type /OCG /Name (Small) /Usage << /Zoom << \(range) >> /Print << /PrintState /ON >> >> >>",
                "<< /Type /OCG /Name (Big) /Usage << /Zoom << /min 2 >> /Print << /PrintState /OFF >> >> >>",
                "<< /Type /OCG /Name (Never) /Usage << /View << /ViewState /OFF >> /Zoom << /min 0 >> /Print << /PrintState /OFF >> >> >>"
            ])
    }

    @MainActor func testZoomLayerAnnotationPixels() async throws {
        let revision = try await ViewerRevision.load(PDFEditingDocument(data: zoomLayers()))
        for backend in [PDFReferenceBackend.mvg, .quartz] {
            for (scale, printing) in [(4, false), (2, false), (4, false), (2, true)] {
                let image = try await revision.image(1, width: 320, annotations: printing ? .print : .screen,
                                                     backend: backend, displayScale: CGFloat(scale))
                let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
                let pixels = [20, 41, 61].map { bytes[44 * 4 * image.bytesPerRow + ($0 - 8) * 16] }
                XCTAssertEqual(pixels, printing || scale == 4 ? [0, 255, 255] : [255, 0, 255], "\(backend) \(scale)")
            }
        }
    }

    @MainActor func testZoomLayerEditAndReopen() async throws {
        let editor = try PDFEditingDocument(data: zoomLayers())
        let runs = try await editor.bodyRuns(page: 1)
        XCTAssertEqual(runs.map(\.text), ["LOW"])
        try await editor.correct(XCTUnwrap(runs.first), text: "OWL")
        let saved = await editor.data
        let reader = try PDFReadingDocument(data: saved)
        XCTAssertTrue(reader.usesZoomLayers)
        for width: CGFloat in [159.99, 160, 240, 80] {
            let page = try await reader.text(1, displayWidth: width)
            let items = try await reader.annotations(1, displayWidth: width)
            XCTAssertEqual(page.text, width < 160 ? "OWL" : "HIGH")
            XCTAssertEqual(items.map(\.id), width < 160 ? [0] : [1])
        }
        let matches = try await reader.find("HIGH", displayWidth: 160)
        let high = try XCTUnwrap(matches.first)
        let word = try await reader.word(at: high.start)
        let selection = try await reader.selection(from: high.start, to: high.end)
        XCTAssertEqual(word?.text, "HIGH")
        XCTAssertEqual(selection.map(\.text), ["HIGH"])
        let low = try await reader.find("OWL", displayWidth: 80)
        let start = try XCTUnwrap(low.first?.start)
        do {
            _ = try await reader.selection(from: start, to: high.end)
            XCTFail("Accepted positions from different zoom levels")
        } catch is PDFUnsupported {}
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("zoom-layers.pdf"))
        }
    }

    func testZoomLayerInvalidRanges() throws {
        for range in ["/min -1", "/max /Invalid", "/min 3 /max 2"] {
            XCTAssertThrowsError(try program(zoomLayers(range)))
        }
    }

    func testLayerUsageRejectsInvalidRules() throws {
        let body = "/OC /Screen BDC 14 20 12 12 re f EMC"
        XCTAssertTrue(try program(usageLayers(body, view: "/Event /View /Category [/View]")).commands.isEmpty)
        XCTAssertThrowsError(try program(usageLayers(body, view: "/Event /View /Category [/Unknown] /OCGs [10 0 R]")))
        XCTAssertThrowsError(try program(usageLayers(body, view: "/Event /View /Category [/View] /OCGs [6 0 R]")))
        XCTAssertThrowsError(try program(usageLayers(body, state: "Unknown")))
        let excluded = usageLayers(body, view: "/Event /View /Category [/View] /OCGs [11 0 R]")
        XCTAssertTrue(try program(excluded).commands.isEmpty)
    }

    @MainActor func testLayerIntentEditAndReopen() async throws {
        let source = layered("""
            /OC /Show BDC BT /F 10 Tf 14 40 Td (ABC) Tj ET EMC
            /OC /Hide BDC BT /F 10 Tf 14 20 Td (SECRET) Tj ET EMC
            """, config: "/Intent [/View /Custom] /BaseState /OFF",
            first: "/Intent /Design", second: "/Intent [/Design /Custom]")
        let editor = try PDFEditingDocument(data: source)
        let runs = try await editor.bodyRuns(page: 1)
        XCTAssertEqual(runs.map(\.text), ["ABC"])
        try await editor.correct(XCTUnwrap(runs.first), text: "CAB")
        let saved = await editor.data
        let hidden = try await PDFReadingDocument(data: saved).find("SECRET")
        XCTAssertTrue(hidden.isEmpty)
        for (bytes, text) in [(source, "ABC"), (saved, "CAB")] {
            XCTAssertEqual(try PDFReadingSnapshot(data: bytes).text(1).text, text)
            let control = fixture("BT /F 10 Tf 14 40 Td (\(text)) Tj ET", baseFont: "Courier")
            let expected = try await PDFMetalDocument(data: control).pageImage(page: 1, width: 240)
            let actual = try await PDFMetalDocument(data: bytes).pageImage(page: 1, width: 240)
            XCTAssertEqual(try XCTUnwrap(actual.dataProvider?.data) as Data,
                           try XCTUnwrap(expected.dataProvider?.data) as Data)
        }
    }

    func testLayerIntentMembership() throws {
        let body = "/OC /Both BDC 14 20 12 12 re f EMC"
        for (policy, shown) in [("/P /AllOff", true), ("/P /AnyOn", false),
                                ("/VE [/Or 10 0 R 11 0 R]", false), ("/VE [/Not 10 0 R]", true),
                                ("/VE [/And [/Not 10 0 R] [/Not 11 0 R]]", true)] {
            let data = layered(body, membership: policy, first: "/Intent [/Design]")
            XCTAssertEqual(try program(data).commands.isEmpty, !shown, policy)
            let disabled = layered(body, config: "/Intent [] /BaseState /OFF", membership: policy)
            XCTAssertFalse(try program(disabled).commands.isEmpty, policy)
        }
        for invalid in ["(View)", "[/View 1]", "[/View (Design)]"] {
            XCTAssertThrowsError(try program(layered(body, config: "/Intent \(invalid)")))
            XCTAssertThrowsError(try program(layered(body, first: "/Intent \(invalid)")))
        }
        let rule = "/AS [<< /Event /View /Category [/Export /View /Print /Zoom] /OCGs [10 0 R] >>]"
        let usage = "/Usage << /Export << /ExportState /OFF >> >>"
        XCTAssertTrue(try program(layered("/OC /Show BDC 14 20 12 12 re f EMC",
                                          config: rule, first: usage)).commands.isEmpty)
    }

    func testOptionalContentMembershipAndXObjects() throws {
        let body = "/OC /Both BDC BT /F 10 Tf 14 40 Td (A) Tj ET EMC"
        for (membership, visible) in [
            ("", true), ("/P /AnyOn", true), ("/P /AnyOff", true), ("/P /AllOn", false), ("/P /AllOff", false),
            ("/P /AllOff /VE [/And 10 0 R [/Not 11 0 R]]", true),
            ("/VE [/Or 11 0 R [/Not 10 0 R]]", false)
        ] {
            let source = layered(body, config: "/BaseState /OFF /ON [10 0 R]", membership: membership)
            XCTAssertEqual(try program(source).glyphs.count, visible ? 1 : 0, membership)
        }
        let shown = try program(layered("/Fm Do /Im Do", image: 10, form: 10))
        XCTAssertEqual(shown.resources.images.count, 1)
        XCTAssertTrue(shown.commands.contains { if case .path = $0 { return true }; return false })
        let hidden = try program(layered("/Fm Do /Im Do"))
        XCTAssertTrue(hidden.resources.images.isEmpty)
        XCTAssertTrue(hidden.commands.isEmpty)
    }

    func testOptionalContentDoesNotLeakOuterActualText() throws {
        let body = """
            /Span << /ActualText (SECRET) >> BDC
            BT /F 10 Tf 14 40 Td (A) Tj /OC /Hide BDC (B) Tj EMC ET EMC
            """
        let visible = try PDFReadingSnapshot(data: layered(body, config: "/BaseState /ON")).text(1)
        XCTAssertEqual(visible.text, "SECRET")
        let mixed = try PDFReadingSnapshot(data: layered(body)).text(1)
        XCTAssertEqual(mixed.text, "A")
    }

    func testOptionalContentRejectsInvalidReferences() throws {
        let body = "/OC /Both BDC EMC"
        XCTAssertThrowsError(try program(layered("/OC /Absent BDC EMC")))
        XCTAssertThrowsError(try program(layered("/OC BMC EMC")))
        XCTAssertThrowsError(try program(layered(body, config: "/ON [10 0 R] /OFF [10 0 R]")))
        XCTAssertThrowsError(try program(layered(body, config: "/OFF [13 0 R]")))
        XCTAssertThrowsError(try program(layered(body, membership: "/VE [/Not 11 0 R 10 0 R]")))
        XCTAssertThrowsError(try program(layered(body, membership: "/VE [/Or 10 0 R 12 0 R]")))
        XCTAssertThrowsError(try program(layered(body, membership: "/P /Invalid")))
        let deep = String(repeating: "[/Not ", count: 40) + "10 0 R" + String(repeating: "]", count: 40)
        XCTAssertThrowsError(try program(layered(body, membership: "/VE " + deep)))
    }

    @MainActor func testStructuredMarkedContent() async throws {
        let body = """
        /Artifact << /Type /Pagination /Subtype /Header /BBox [12 52 58 56] /Attached [/Top /Left] >> BDC
        12 52 46 4 re f EMC
        /P << /Info [<< /Visible true >> null false] >> DP
        /Span << /MCID 8 /ActualText <FEFF4E2D6587> /A << /O /Layout /BBox [12 20 40 35]
            /Extras [1 [2 3] << /MCID 99 /ActualText (nested) >>] >> >> BDC
        BT /G 12 Tf 12 30 Td (AB) Tj ET EMC
        """
        let data = fixture(body, baseFont: "Helvetica")
        let parsed = try program(data)
        XCTAssertEqual(parsed.spans.map(\.mcid), [nil, 8])
        XCTAssertEqual(parsed.glyphs.count, 2)
        XCTAssertEqual(try PDFReadingSnapshot(data: data).text(1).text, "中文")
        let doc = try XCTUnwrap(PDFDocument(data: data))
        let note = PDFAnnotation(bounds: CGRect(x: 50, y: 30, width: 12, height: 12),
                                 forType: .text, withProperties: nil)
        note.contents = "保留结构"
        doc.page(at: 0)?.addAnnotation(note)
        let saved = try doc.serialized()
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "中文")
        XCTAssertEqual(PDFDocument(data: saved)?.page(at: 0)?.annotations.first?.contents, "保留结构")
        let hits = try await PDFReadingDocument(data: saved).find("中文")
        XCTAssertEqual(hits.count, 1)
        let size = CGSize(width: 160, height: 120)
        let before = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 160, size: size, annotations: .omitted)
        let after = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 160, size: size, annotations: .omitted)
        XCTAssertEqual(try XCTUnwrap(before.dataProvider?.data) as Data, try XCTUnwrap(after.dataProvider?.data) as Data)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("structured-content.pdf"))
        }
    }

    func testStructuredCMapMetadataAndInvalidProperties() throws {
        let metadata = "/Metadata << /Version [1 2] /Flags << /Vertical false >> >> def "
        let map = try UnicodeMap(Data((metadata + "1 beginbfchar <01> <4E2D> endbfchar").utf8), width: 1)
        XCTAssertEqual(map.values[1], "中")
        let encoding = try CIDEncoding(Data((metadata + "1 begincodespacerange <00> <FF> endcodespacerange "
            + "1 begincidchar <01> 42 endcidchar").utf8))
        XCTAssertEqual(encoding.cids[CIDEncoding.key([1])], 42)
        let deep = String(repeating: "[", count: 40) + String(repeating: "]", count: 40)
        let wide = "[" + String(repeating: "0 ", count: 4097) + "]"
        for value in ["[1 2", "[Q]", "<< /A 1 /A 2 >>", "<< /A >>", "true false", "1 0 R", deep, wide] {
            XCTAssertThrowsError(try program(fixture("/Span << /A \(value) >> BDC EMC")), value)
        }
        XCTAssertThrowsError(try program(fixture("/Span << /ActualText [(A)] >> BDC EMC")))
        XCTAssertThrowsError(try program(fixture("/Span << /MCID [1] >> BDC EMC")))
    }

    func testCompatibilitySectionsAndMarkedPoints() throws {
        let parsed = try program(fixture("BX /P MP /P << /MCID 2 >> DP 1 i BX 2 Foo EX 12 20 8 7 re f EX"))
        XCTAssertEqual(parsed.commands.count, 1)
        for bad in ["Foo", "EX", "BX", "BX /S sh EX", "BX 2 cm EX", "1 MP", "/P 2 DP", "120 i"] {
            XCTAssertThrowsError(try program(fixture(bad)), bad)
        }
    }

    @MainActor func testRectangularCMapPrefixesAndEditing() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func map(_ body: String, _ fields: String = "") -> String {
            "<< /Length \(body.utf8.count) \(fields) >>\nstream\n\(body)\nendstream"
        }
        let encoding = """
        2 begincodespacerange <9140> <93FE> <91308130> <9339FE39> endcodespacerange
        3 begincidchar <9141> 36 <92318131> 37 <9342> 38 endcidchar
        """
        let bytes = fixture("BT /T 10 Tf 12 38 Td <9141923181319342> Tj ET",
            annotation: "/Resources << /Font << /T 10 0 R >> >>", font: font, extraObjects: [
                """
                << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding 11 0 R /ToUnicode 12 0 R
                /DescendantFonts [<< /Subtype /CIDFontType2 /DW 600 /BaseFont /ArialMT
                /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                /FontDescriptor << /FontFile2 7 0 R >> >>] >>
                """,
                map("1 begincidchar <9241> 39 endcidchar", "/UseCMap 13 0 R"),
                map("4 beginbfchar <9141> <0041> <92318131> <0042> <9342> <0043> <9241> <0044> endbfchar"),
                map(encoding)
            ])
        let original = try program(bytes)
        XCTAssertEqual(original.glyphs.map { $0.id.value }, [36, 37, 38])
        XCTAssertEqual(try PDFReadingSnapshot(data: bytes).text(1).text, "ABC")
        let editor = try PDFEditingDocument(data: bytes)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "DBA")
        let saved = await editor.data
        let reopened = try program(saved)
        XCTAssertEqual(reopened.glyphs.map { $0.id.value }, [39, 37, 36])
        XCTAssertEqual(reopened.glyphs.map(\.transform), original.glyphs.map(\.transform))
        let hits = try await PDFReadingDocument(data: saved).find("DBA")
        XCTAssertEqual(hits.count, 1)
        _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 240)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("rectangular-cmap.pdf"))
        }
        let parsed = try CIDEncoding(Data(encoding.utf8))
        var index = 0
        XCTAssertThrowsError(try parsed.nextCode([0x92, 0x31, 0x81], at: &index))
        XCTAssertEqual(index, 0)
        for bad in [encoding.replacingOccurrences(of: "9140", with: "9131"),
                    encoding + " 1 begincidchar <9220> 42 endcidchar"] {
            XCTAssertThrowsError(try CIDEncoding(Data(bad.utf8)))
        }
    }

    func testThirdByteSeparatesVariableCodeLengths() throws {
        let map = try CIDEncoding(Data("""
            2 begincodespacerange <812040> <8222FE> <81203000> <822239FF> endcodespacerange
            2 begincidchar <81213000> 37 <822141> 39 endcidchar
            """.utf8))
        let data: [UInt8] = [0x81, 0x21, 0x30, 0, 0x82, 0x21, 0x41]
        var offset = 0
        XCTAssertEqual(try map.cid(map.nextCode(data, at: &offset)), 37)
        XCTAssertEqual(try map.cid(map.nextCode(data, at: &offset)), 39)
        XCTAssertEqual(offset, data.count)
        // A genuine conflict cannot be resolved by splitting the ranges.
        let conflict = "2 begincodespacerange <812040> <8222FE> <81203000> <822241FF> endcodespacerange "
        XCTAssertThrowsError(try CIDEncoding(Data((conflict + "1 begincidchar <812141> 1 endcidchar").utf8)))
    }

    func testWideCMapSpacesAndInvalidPrefixes() throws {
        let full = try CIDEncoding(Data("""
            1 begincodespacerange <00000000> <FFFFFFFF> endcodespacerange
            2 begincidchar <00000000> 1 <FFFFFFFF> 2 endcidchar
            """.utf8))
        XCTAssertEqual(full.spaces.count, 1)
        XCTAssertEqual(full.cids.count, 2)
        var i = 0
        let bytes: [UInt8] = [0, 0, 0, 0, 255, 255, 255, 255]
        XCTAssertEqual(try full.cid(full.nextCode(bytes, at: &i)), 1)
        XCTAssertEqual(try full.cid(full.nextCode(bytes, at: &i)), 2)
        XCTAssertEqual(i, bytes.count)
        for space in ["<0000> <0000> <00000000> <000000FF>",
                      "<000000> <000001> <00000100> <00000200>",
                      "<00000000> <000000FF> <000000FF> <00000100>",
                      "<0000> <000000> <00000000> <FFFFFFFF>",
                      "<00000000> <FFFFFFFF> <FFFFFFFFFF> <FFFFFFFFFF>"] {
            let body = "2 begincodespacerange \(space) endcodespacerange 1 begincidchar <00000000> 1 endcidchar"
            XCTAssertThrowsError(try CIDEncoding(Data(body.utf8)), space)
        }
        for pair in ["<000000> <00000000>", "<00000000> <FFFFFFFF>", "<FFFFFFFF> <00000000>"] {
            let body = "1 beginbfrange \(pair) <0041> endbfrange"
            XCTAssertThrowsError(try UnicodeMap(Data(body.utf8), width: 0), pair)
        }
    }

    func testImplicitNotDefCodeBoundaries() throws {
        let map = try CIDEncoding(Data("""
            4 begincodespacerange <41> <42> <8140> <817F> <820000> <8200FF> <F0000000> <FFFFFFFF> endcodespacerange
            """.utf8))
        XCTAssertTrue(map.cids.isEmpty)
        XCTAssertTrue(map.notDef.isEmpty)
        var offset = 0
        let bytes: [UInt8] = [65, 0x81, 65, 0x82, 0, 65, 255, 255, 255, 255]
        for width in 1...4 {
            let code = try map.nextCode(bytes, at: &offset)
            XCTAssertEqual(CIDEncoding.width(code), width)
            XCTAssertEqual(map.cid(code), 0)
        }
        XCTAssertEqual(offset, bytes.count)
        for bad: [UInt8] in [[0x40], [0x81], [0x81, 0x80], [0x82, 0], [255, 255, 255]] {
            var start = 0
            XCTAssertThrowsError(try map.nextCode(bad, at: &start))
            XCTAssertEqual(start, 0)
        }
        XCTAssertThrowsError(try CIDEncoding(Data()))
    }

    @MainActor func testImplicitNotDefMetricsAndEditing() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func map(_ fields: String, _ body: String) -> String {
            "<< /Length \(body.utf8.count) \(fields) >>\nstream\n\(body)\nendstream"
        }
        func sample(_ vertical: Bool, explicit: Bool, text: String) -> Data {
            fixture("BT /T 10 Tf 24 58 Td (\(text)) Tj ET", annotation: "/Resources << /Font << /T 10 0 R >> >>",
                font: font, extraObjects: [
                """
                << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding 11 0 R /ToUnicode 12 0 R
                /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT
                /W [0 [450] 36 [600 600 600]] /W2 [0 [-750 225 880] 36 38 -900 300 880]
                /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                /FontDescriptor << /FontFile2 7 0 R >> >>] >>
                """,
                map("/UseCMap 13 0 R", "1 beginnotdefchar <44> 38 endnotdefchar"),
                map("", "1 beginbfrange <41> <44> <0041> endbfrange"),
                map("/WMode \(vertical ? 1 : 0)", """
                    1 begincodespacerange <41> <44> endcodespacerange
                    2 begincidchar <41> 36 <43> 37 endcidchar
                    \(explicit ? "1 begincidchar <42> 0 endcidchar" : "")
                    """)
            ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for vertical in [false, true] {
            let data = sample(vertical, explicit: false, text: "ABCD")
            let before = try program(data)
            XCTAssertEqual(before.glyphs.map { $0.id.value }, [36, 0, 37, 38])
            let positions = before.glyphs.map { vertical ? $0.transform.ty : $0.transform.tx }
            XCTAssertEqual(positions[2] - positions[1], vertical ? 7.5 : 4.5, accuracy: 1e-6)
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            XCTAssertEqual(runs.map(\.text), ["ABCD"])
            try await editor.correct(XCTUnwrap(runs.first), text: "CBAD")
            let saved = await editor.data
            let after = try program(saved)
            XCTAssertEqual(after.glyphs.map { $0.id.value }, [37, 0, 36, 38])
            XCTAssertEqual(after.glyphs.map(\.transform), before.glyphs.map(\.transform))
            let reader = try PDFReadingDocument(data: saved)
            let hits = try await reader.find("CBA")
            let match = try XCTUnwrap(hits.first)
            let selection = try await reader.selection(from: match.start, to: match.end)
            XCTAssertEqual(selection.map(\.text), ["CBA"])
            let actual = try await pixels(saved)
            let reference = try await pixels(sample(vertical, explicit: true, text: "CBAD"))
            XCTAssertEqual(actual, reference)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let filename = vertical ? "cid-zero-v.pdf" : "cid-zero-h.pdf"
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent(filename))
            }
        }
    }

    func testNotDefIntervals() throws {
        let wide = try CIDEncoding(Data("""
            1 begincodespacerange <00000000> <FFFFFFFF> endcodespacerange
            1 beginnotdefrange <00000000> <FFFFFFFF> 65535 endnotdefrange
            """.utf8))
        XCTAssertEqual(wide.notDef.count, 1)
        XCTAssertTrue(wide.cids.isEmpty)
        var i = 0
        let bytes: [UInt8] = [0, 0, 0, 0, 255, 255, 255, 255]
        XCTAssertEqual(try wide.cid(wide.nextCode(bytes, at: &i)), 65535)
        XCTAssertEqual(try wide.cid(wide.nextCode(bytes, at: &i)), 65535)
        XCTAssertEqual(i, bytes.count)
        let space = "2 begincodespacerange <00> <1F> <30> <7F> endcodespacerange "
        for bad in ["1 beginnotdefrange <10> <31> 1 endnotdefrange",
                    "1 beginnotdefchar <01> 65536 endnotdefchar",
                    "1 beginnotdefrange <00> <0001> 1 endnotdefrange",
                    "2 beginnotdefrange <00> <05> 1 <05> <09> 2 endnotdefrange",
                    "1 beginnotdefchar <00> 5 endcidchar"] {
            XCTAssertThrowsError(try CIDEncoding(Data((space + bad).utf8)), bad)
        }
    }

    @MainActor func testNotDefEditingAndReopen() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func map(_ fields: String, _ body: String) -> String {
            "<< /Length \(body.utf8.count) \(fields) >>\nstream\n\(body)\nendstream"
        }
        for vertical in [false, true] {
            let data = fixture("BT /T 10 Tf 24 58 Td (ABCD) Tj ET", annotation: "/Resources << /Font << /T 10 0 R >> >>",
                font: font, extraObjects: [
                """
                << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding 11 0 R /ToUnicode 12 0 R
                /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT
                /W [36 [400 500 600]] /W2 [36 [-700 200 880 -800 250 880 -900 300 880]]
                /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                /FontDescriptor << /FontFile2 7 0 R >> >>] >>
                """,
                map("/UseCMap 13 0 R", "1 beginnotdefchar <42> 37 endnotdefchar"),
                map("", "1 beginbfrange <41> <44> <0041> endbfrange"),
                map("/WMode \(vertical ? 1 : 0)", """
                    1 begincodespacerange <00> <FF> endcodespacerange
                    1 begincidchar <43> 38 endcidchar
                    1 beginnotdefrange <41> <44> 36 endnotdefrange
                    """)
            ])
            let before = try program(data)
            XCTAssertEqual(before.glyphs.map { $0.id.value }, [36, 37, 38, 36])
            let positions = before.glyphs.map { vertical ? $0.transform.ty : $0.transform.tx }
            XCTAssertEqual(positions[1] - positions[0], vertical ? 7 : 4, accuracy: 1e-6)
            XCTAssertEqual(positions[2] - positions[1], vertical ? 8 : 5, accuracy: 1e-6)
            XCTAssertEqual(try PDFReadingSnapshot(data: data).text(1).text, "ABCD")
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "DBCA")
            let saved = await editor.data
            let after = try program(saved)
            XCTAssertEqual(after.glyphs.map { $0.id.value }, [36, 37, 38, 36])
            XCTAssertEqual(after.glyphs.map(\.transform), before.glyphs.map(\.transform))
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "DBCA")
            XCTAssertTrue(String(decoding: saved, as: UTF8.self).contains("3 beginnotdefrange"))
            _ = try await PDFMetalDocument(data: saved).render(page: 1, pixels: CGSize(width: 160, height: 120))
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let filename = vertical ? "notdef-v.pdf" : "notdef-h.pdf"
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent(filename))
            }
        }
    }

    func testRejectMalformedCIDEncodings() throws {
        let space = "1 begincodespacerange <00> <7F> endcodespacerange"
        for input in ["1 begincidchar <01> 3 endcidchar", "\(space) 1 begincidchar <FF> 3 endcidchar",
                      "\(space) 1 begincidrange <01> <02> 65535 endcidrange",
                      "\(space) 2 begincidchar <01> 3 <01> 4 endcidchar",
                      "\(space) 1 begincodespacerange <0100> <01FF> endcodespacerange 1 begincidchar <01> 1 endcidchar",
                      "/WMode 2 def \(space) 1 begincidchar <01> 3 endcidchar"] {
            XCTAssertThrowsError(try CIDEncoding(Data(input.utf8)), input)
        }
    }

    #if os(macOS)
    @MainActor func testFullBMPToUnicodeEditing() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let body = """
        /CIDInit /ProcSet findresource begin 12 dict begin begincmap
        /CMapName /FullBMP def /CMapType 2 def
        1 begincodespacerange <0000> <FFFF> endcodespacerange
        1 beginbfrange <0000> <FFFF> <0000> endbfrange
        endcmap CMapName currentdict /CMap defineresource pop end end
        """
        let gids = String(repeating: "0000", count: 65) + "002400250026>"
        let data = fixture("BT /T 12 Tf 16 35 Td <004100420043> Tj ET",
            annotation: "/Resources << /Font << /T 10 0 R >> >>", font: font, extraObjects: [
                """
                << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding /Identity-H /ToUnicode 11 0 R
                /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT /DW 600
                /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                /CIDToGIDMap 12 0 R /FontDescriptor << /FontFile2 7 0 R >> >>] >>
                """,
                "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream",
                "<< /Length \(gids.utf8.count) /Filter /ASCIIHexDecode >>\nstream\n\(gids)\nendstream"
            ])
        let reader = try PDFReadingDocument(data: data)
        let hits = try await reader.find("ABC")
        XCTAssertEqual(hits.count, 1)
        let editor = try PDFEditingDocument(data: data)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "CAB")
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "CAB")
        XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [38, 36, 37])
        _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 320)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("full-bmp.pdf"))
        }
    }

    @MainActor func testDirectNamedToUnicode() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        var gids = [String](repeating: "0000", count: 4560)
        gids[4559] = "0024"
        gids[3795] = "0025"
        let hex = gids.joined() + ">"
        func sample(_ key: String, invisible: Bool = false) -> Data {
            let file = invisible ? "" : "/FontFile2 7 0 R"
            return fixture("BT /T 12 Tf \(invisible ? 3 : 0) Tr 16 35 Td <11CF0ED3> Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: font, extraObjects: [
                    """
                    << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding /Identity-H /ToUnicode /\(key)
                    /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT /DW 600
                    /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                    /FontDescriptor << /Type /FontDescriptor /FontName /ArialMT /Flags 4 /FontBBox [-665 -325 2000 1040]
                    /ItalicAngle 0 /Ascent 905 /Descent -212 /CapHeight 716 /StemV 80 \(file) >>
                    \(invisible ? "" : "/CIDToGIDMap 11 0 R") >>] >>
                    """,
                    "<< /Filter /ASCIIHexDecode /Length \(hex.utf8.count) >>\nstream\n\(hex)\nendstream"
                ])
        }
        let data = sample("Adobe-GB1-UCS2")
        XCTAssertEqual(try program(data).glyphs.map { $0.id.value }, [36, 37])
        let hits = try await PDFReadingDocument(data: data).find("中文")
        XCTAssertEqual(hits.count, 1)
        let ocr = sample("Adobe-GB1-UCS2", invisible: true)
        XCTAssertEqual(try PDFReadingSnapshot(data: ocr).text(1).text, "中文")
        for bad in ["Unknown-UCS2", "Identity-H", "UniGB-UCS2-H"] {
            XCTAssertThrowsError(try PDFReadingSnapshot(data: sample(bad)).text(1))
        }
        let editor = try PDFEditingDocument(data: data)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "文中")
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "文中")
        XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [37, 36])
        _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 320)
        let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: saved as CFData)!))
        try withExtendedLifetime(doc) {
            let resources = try XCTUnwrap(dict(XCTUnwrap(doc.page(at: 1)?.dictionary), "Resources"))
            let fonts = try XCTUnwrap(dict(resources, "Font"))
            let map = try XCTUnwrap(stream(XCTUnwrap(dict(fonts, "T")), "ToUnicode"))
            XCTAssertFalse(try String(decoding: decoded(map), as: UTF8.self).contains("usecmap"))
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("direct-unicode.pdf"))
        }
    }

    @MainActor func testNamedToUnicodeBaseAndLocalOverrides() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func sample(_ fields: String, _ prefix: String, _ codes: String, viaState: Bool = false) -> Data {
            let body = prefix + "3 beginbfchar <0022> <0042> <0023> <0041> <0025> <0041> endbfchar"
            let binding = viaState ? "/T gs" : "/T 10 Tf"
            let states = viaState ? "/ExtGState << /T 12 0 R /Shared 12 0 R >>" : ""
            return fixture("BT \(binding) 16 35 Td <\(codes)> Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> \(states) >>", font: font, extraObjects: [
                """
                << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding /Identity-H /ToUnicode 11 0 R
                /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT /DW 600
                /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                /FontDescriptor << /FontFile2 7 0 R >> >>] >>
                """,
                "<< /Length \(body.utf8.count) \(fields) >>\nstream\n\(body)\nendstream",
                "<< /Type /ExtGState /Font 13 0 R /ca 0.75 /LW 2 >>",
                "[10 0 R 10]"
            ])
        }
        let named = "/Adobe-GB1-UCS2 usecmap "
        let viaState = sample("", named, "002200230024", viaState: true)
        let direct = sample("", named, "002200230024")
        XCTAssertEqual(try program(viaState).glyphs.map(\.transform), try program(direct).glyphs.map(\.transform))
        let editor = try PDFEditingDocument(data: viaState)
        let stateRuns = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(stateRuns.first), text: "CAB")
        let edited = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: edited).text(1).text, "CAB")
        XCTAssertEqual(try program(edited).glyphs.map { $0.id.value }, [36, 35, 34])
        _ = try await PDFMetalDocument(data: edited).pageImage(page: 1, width: 320)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try edited.write(to: URL(fileURLWithPath: dir).appendingPathComponent("graphics-state-font.pdf"))
        }
        let conflict = try PDFEditingDocument(data: sample("", named, "0022002300240025"))
        let ambiguous = try await conflict.bodyRuns(page: 1)
        do {
            try await conflict.correct(XCTUnwrap(ambiguous.first), text: "AACA")
            XCTFail("Two different codes for A are present in this font on the page")
        } catch is PDFUnsupported {}
        for (fields, prefix) in [("/UseCMap /Adobe-GB1-UCS2", ""), ("", named)] {
            let data = sample(fields, prefix, "002200230024")
            let reader = try PDFReadingDocument(data: data)
            let hits = try await reader.find("BAC")
            XCTAssertEqual(hits.count, 1)
            let edit = try PDFEditingDocument(data: data)
            let runs = try await edit.bodyRuns(page: 1)
            try await edit.correct(XCTUnwrap(runs.first), text: "CAB")
            let saved = await edit.data
            XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [36, 35, 34])
            let reopened = try PDFReadingDocument(data: saved)
            let page = try await reopened.text(1)
            XCTAssertEqual(page.text, "CAB")
            let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: saved as CFData)!))
            let resources = try XCTUnwrap(dict(XCTUnwrap(doc.page(at: 1)?.dictionary), "Resources"))
            let fonts = try XCTUnwrap(dict(resources, "Font"))
            let map = try XCTUnwrap(stream(XCTUnwrap(dict(fonts, "T")), "ToUnicode"))
            XCTAssertFalse(has(try XCTUnwrap(CGPDFStreamGetDictionary(map)), "UseCMap"))
            XCTAssertFalse(try String(decoding: decoded(map), as: UTF8.self).contains("usecmap"))
            if fields.isEmpty, let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("named-unicode-base.pdf"))
            }
        }
    }

    @MainActor func testLargeInheritedFourByteMapsStayCompactAfterEditing() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func map(_ body: String, parent: Int? = nil) -> String {
            let fields = parent.map { "/UseCMap \($0) 0 R" } ?? ""
            return "<< /Length \(body.utf8.count) \(fields) >>\nstream\n\(body)\nendstream"
        }
        // Exactly 262144 entries. A per-character encoding alone exceeds 4 MiB.
        let cid = (0...3).map { "<810\($0)0000> <810\($0)FFFF> 0" }.joined(separator: "\n")
        let unicode = (0...3).map {
            "<810\($0)0000> <810\($0)7FFF> <1000>\n<810\($0)8000> <810\($0)FFFF> <1000>"
        }.joined(separator: "\n")
        let data = fixture("BT /T 10 Tf 14 42 Td <810000248100002581000026> Tj ET",
            annotation: "/Resources << /Font << /T 10 0 R >> >>", font: font, extraObjects: [
                """
                << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding 11 0 R /ToUnicode 12 0 R
                /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT /DW 600
                /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                /FontDescriptor << /FontFile2 7 0 R >> >>] >>
                """,
                map("1 begincidchar <81000025> 39 endcidchar", parent: 13),
                map("1 beginbfrange <81000024> <81000026> <0041> endbfrange", parent: 14),
                map("1 begincodespacerange <81000000> <8103FFFF> endcodespacerange 4 begincidrange \(cid) endcidrange"),
                map("8 beginbfrange \(unicode) endbfrange")
            ])
        let editor = try PDFEditingDocument(data: data)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "CAB")
        let saved = await editor.data
        XCTAssertLessThan(saved.count - data.count, 100_000)
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "CAB")
        XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [38, 36, 39])
        let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: saved as CFData)!))
        try withExtendedLifetime(doc) {
            let resources = try XCTUnwrap(dict(XCTUnwrap(doc.page(at: 1)?.dictionary), "Resources"))
            let face = try XCTUnwrap(dict(XCTUnwrap(dict(resources, "Font")), "T"))
            let encoding = try CIDEncoding(decoded(XCTUnwrap(stream(face, "Encoding"))))
            let mapping = try UnicodeMap(decoded(XCTUnwrap(stream(face, "ToUnicode"))), width: 0)
            XCTAssertEqual(encoding.cids.count, 262_144)
            XCTAssertEqual(mapping.values.count, 262_144)
            for raw in [0x23, 0x24, 0x25, 0x26, 0x27, 0xff, 0x100, 0x7fff, 0x8000, 0xffff, 0x10000, 0x3ffff] {
                let key = CIDEncoding.key([0x81, UInt8(raw >> 16), UInt8(truncatingIfNeeded: raw >> 8), UInt8(truncatingIfNeeded: raw)])
                XCTAssertEqual(encoding.cid(key), raw == 0x25 ? 39 : raw & 0xffff)
                let scalar = (0x24...0x26).contains(raw) ? raw - 0x24 + 65 : 0x1000 + (raw & 0x7fff)
                XCTAssertEqual(mapping.values[key], String(try XCTUnwrap(Unicode.Scalar(scalar))))
            }
        }
        _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 320)
    }

    @MainActor func testInheritedEncodingAndUnicodeMaps() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func map(_ fields: String, _ body: String) -> String {
            "<< /Length \(body.utf8.count) \(fields) >>\nstream\n\(body)\nendstream"
        }
        func sample(base: String = "13 0 R", parent: String = "14 0 R",
                    bodyNames: Bool = false, extra: String = "",
                    child: String = "/BaseCID usecmap 1 begincidchar <42> 37 endcidchar") -> Data {
            fixture("BT /T 10 Tf 44 62 Td (ABC) Tj ET", annotation: "/Resources << /Font << /T 10 0 R /Shared 10 0 R >> >>",
                    font: font, extraObjects: [
                """
                << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding 11 0 R /ToUnicode 12 0 R
                /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT /DW 600
                /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                /FontDescriptor << /FontFile2 7 0 R >> >>] >>
                """,
                map("/UseCMap \(base)", child),
                map("/UseCMap \(parent)", "/BaseUnicode usecmap 1 beginbfchar <42> <0042> endbfchar"),
                map(bodyNames ? "/WMode 1" : "/CMapName /BaseCID /WMode 1", """
                    \(bodyNames ? "/CMapName /BaseCID def" : "")
                    \(extra)
                    1 begincodespacerange <00> <FF> endcodespacerange
                    3 begincidchar <41> 36 <42> 55 <43> 38 endcidchar
                    """),
                map(bodyNames ? "/UseCMap 15 0 R" : "/CMapName /BaseUnicode /UseCMap 15 0 R", """
                    % /CMapName /Decoy def
                    (/CMapName /Ignored def) pop
                    \(bodyNames ? "/CMapName /BaseUnicode def" : "")
                    1 beginbfchar <43> <0043> endbfchar
                    """),
                map("", "3 beginbfchar <41> <0041> <42> <0058> <43> <0059> endbfchar")
            ])
        }
        let embedded = sample(bodyNames: true)
        let original = try program(embedded)
        XCTAssertEqual(original.glyphs.map { $0.id.value }, [36, 37, 38])
        XCTAssertEqual(try PDFReadingSnapshot(data: embedded).text(1).text, "ABC")
        XCTAssertThrowsError(try program(sample(bodyNames: true, extra: "/CMapName /Conflict def")))
        XCTAssertThrowsError(try program(sample(bodyNames: true, child: "/Other usecmap")))
        let embeddedEditor = try PDFEditingDocument(data: embedded)
        let embeddedRuns = try await embeddedEditor.bodyRuns(page: 1)
        try await embeddedEditor.correct(XCTUnwrap(embeddedRuns.first), text: "BCA")
        let embeddedCopy = await embeddedEditor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: embeddedCopy).text(1).text, "BCA")
        XCTAssertEqual(try program(embeddedCopy).glyphs.map { $0.id.value }, [37, 38, 36])
        let data = sample()
        let parsed = try program(data)
        XCTAssertEqual(parsed.glyphs.map { $0.id.value }, [36, 37, 38])
        XCTAssertEqual(parsed.glyphs[1].transform.ty - parsed.glyphs[0].transform.ty, 10, accuracy: 1e-6)
        let reader = try PDFReadingDocument(data: data)
        let matches = try await reader.find("ABC")
        XCTAssertEqual(matches.count, 1)
        let edit = try PDFEditingDocument(data: data)
        let runs = try await edit.bodyRuns(page: 1)
        try await edit.correct(XCTUnwrap(runs.first), text: "CBA")
        let saved = await edit.data
        func verifyLocalMaps(_ bytes: Data, pages: Int = 1) throws {
            let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: bytes as CFData)!))
            try withExtendedLifetime(doc) {
                XCTAssertEqual(doc.numberOfPages, pages)
                for number in 1...pages {
                    let page = try XCTUnwrap(doc.page(at: number)?.dictionary)
                    let resources = try XCTUnwrap(dict(page, "Resources"))
                    let fonts = try XCTUnwrap(dict(resources, "Font"))
                    for key in ["Encoding", "ToUnicode"] {
                        let primary = try XCTUnwrap(stream(XCTUnwrap(dict(fonts, "T")), key))
                        let shared = try XCTUnwrap(stream(XCTUnwrap(dict(fonts, "Shared")), key))
                        XCTAssertEqual(primary, shared)
                        XCTAssertEqual(has(try XCTUnwrap(CGPDFStreamGetDictionary(shared)), "UseCMap"), number != 1)
                        XCTAssertEqual(try String(decoding: decoded(primary), as: UTF8.self).contains("usecmap"), number != 1)
                    }
                }
            }
        }
        try verifyLocalMaps(saved)
        try verifyLocalMaps(embeddedCopy)
        // A page copy shares the original font object. Editing page one
        // must leave both page-two aliases and their embedded bases intact.
        let pair = try PDFEditingDocument(data: data)
        try await pair.organize(.duplicate, page: 1, expected: pair.revision)
        let firstPage = try await pair.bodyRuns(page: 1)
        try await pair.correct(XCTUnwrap(firstPage.first), text: "CAB")
        let sharedBytes = await pair.data
        try verifyLocalMaps(sharedBytes, pages: 2)
        let opened = try PDFReadingSnapshot(data: sharedBytes)
        XCTAssertEqual(try opened.text(1).text, "CAB")
        XCTAssertEqual(try opened.text(2).text, "ABC")
        let batch = try PDFEditingDocument(data: data)
        let targets = try await batch.bodyRuns(page: 1)
        try await batch.replaceBodyText([(try XCTUnwrap(targets.first), "BAC")])
        let copy = await batch.data
        try verifyLocalMaps(copy)
        XCTAssertEqual(try program(copy).glyphs.map { $0.id.value }, [37, 36, 38])
        let after = try program(saved)
        XCTAssertEqual(after.glyphs.map { $0.id.value }, [38, 37, 36])
        XCTAssertEqual(after.glyphs.map(\.transform), parsed.glyphs.map(\.transform))
        let reopened = try PDFReadingDocument(data: saved)
        let words = try await reopened.text(1)
        XCTAssertEqual(words.text, "CBA")
        _ = try await PDFMetalDocument(data: saved).render(page: 1, pixels: CGSize(width: 160, height: 120))
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try embeddedCopy.write(to: URL(fileURLWithPath: dir).appendingPathComponent("body-named-map.pdf"))
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("inherited-map.pdf"))
        }
        XCTAssertThrowsError(try program(sample(base: "11 0 R")))
        XCTAssertThrowsError(try program(sample(child: "/Other usecmap")))
        let cyclic = try PDFReadingDocument(data: sample(parent: "12 0 R"))
        do {
            _ = try await cyclic.text(1)
            XCTFail("Cyclic ToUnicode should fail")
        } catch is PDFUnsupported {}
    }
    #endif

    func testPredefinedTablesAndInheritance() throws {
        XCTAssertEqual(PredefinedCMap.encodings.count, 138)
        let kanaCounts = ["Hankaku": 221, "Hiragana": 92, "Katakana": 95, "Roman": 95, "WP-Symbol": 117]
        for (key, collection) in PredefinedCMap.encodings.sorted(by: { $0.key < $1.key }) {
            let family = String(key.dropLast(2))
            let mode = key.suffix(1)
            let map = try PredefinedCMap.encoding(key)
            XCTAssertEqual(map.vertical, mode == "V", family)
            XCTAssertEqual(map.collection, collection)
            XCTAssertFalse(map.inherited)
            if let count = kanaCounts[key] {
                XCTAssertEqual(map.cids.count, count, key)
            } else {
                XCTAssertGreaterThan(map.cids.count, 5000, key)
            }
            if family.contains("-UTF") {
                let sample: (String, Int)
                switch collection {
                case "GB1": sample = ("\u{20087}", 22048)
                case "CNS1": sample = ("\u{20021}", 15861)
                case "Japan1": sample = ("\u{1b132}", mode == "V" ? 12270 : 12269)
                default: sample = ("가", 1086)
                }
                let encoding: String.Encoding = family.hasSuffix("8") ? .utf8
                    : family.hasSuffix("16") ? .utf16BigEndian : .utf32BigEndian
                let bytes = Array(try XCTUnwrap(sample.0.data(using: encoding)))
                var index = 0
                let code = try map.nextCode(bytes, at: &index)
                XCTAssertEqual(index, bytes.count)
                XCTAssertEqual(map.cid(code), sample.1, family)
                XCTAssertEqual(map.sourceEncoding?.text(code), sample.0, family)
            }
        }
        for collection in Set(PredefinedCMap.encodings.values) {
            let values = try PredefinedCMap.unicode(collection)
            XCTAssertGreaterThan(values.count, 5000)
            let base = "Adobe-\(collection)-UCS2"
            let layer = CMapLayer(bytes: Data("/\(base) usecmap".utf8), writingMode: nil,
                                  parentName: base, hasParentStream: false)
            let child = try UnicodeMap(layers: [layer], width: 0)
            XCTAssertEqual(child.values, try PredefinedCMap.unicode(collection))
            XCTAssertThrowsError(try UnicodeMap(layers: [layer], width: 1))
        }
        let conflict = CMapLayer(bytes: Data("/Adobe-Japan1-UCS2 usecmap".utf8), writingMode: nil,
                                 parentName: "Adobe-GB1-UCS2", hasParentStream: false)
        XCTAssertThrowsError(try UnicodeMap(layers: [conflict], width: 2))
        XCTAssertThrowsError(try UnicodeMap(Data("/Adobe-GB1-UCS2 usecmap /Adobe-GB1-UCS2 usecmap".utf8), width: 2))
        let carry = try UnicodeMap(Data("1 beginbfrange <01> <02> <6fff> endbfrange".utf8), width: 1)
        XCTAssertEqual(carry.values[2], "\u{7000}")
        XCTAssertThrowsError(try UnicodeMap(Data("1 beginbfrange <01> <02> <ffff> endbfrange".utf8), width: 1))
        XCTAssertEqual(try PredefinedCMap.encoding("KSCms-UHC-H").cid(0xb0a1), 1086)
        XCTAssertEqual(try PredefinedCMap.encoding("HKscs-B5-H").cid(0x8943), 17718)
        XCTAssertEqual(try PredefinedCMap.encoding("90msp-RKSJ-H").cid(0x82a0), 843)
        XCTAssertEqual(try PredefinedCMap.encoding("CNS-EUC-H").cid(CIDEncoding.key([0x8e, 0xa1, 0xa1, 0xa1])), 99)
        let half = try PredefinedCMap.encoding("UniJIS-UCS2-HW-H")
        XCTAssertEqual(half.cid(0x41), 264)
        XCTAssertEqual(half.sourceEncoding?.text(0x41), "A")
        let gbk2k = try PredefinedCMap.encoding("GBK2K-H")
        let mixed: [UInt8] = [0x81, 0x30, 0x84, 0x36, 0xd6, 0xd0, 0x41]
        var offset = 0
        for expected in [22354, 4559, 34] {
            let code = try gbk2k.nextCode(mixed, at: &offset)
            XCTAssertEqual(gbk2k.cid(code), expected)
        }
        XCTAssertEqual(offset, mixed.count)
        offset = 0
        XCTAssertThrowsError(try gbk2k.nextCode([0x81, 0x30, 0x84], at: &offset))
        XCTAssertEqual(offset, 0)
        let gbk = try PredefinedCMap.encoding("GBK-EUC-H")
        XCTAssertEqual(gbk.length(0x41), 1)
        XCTAssertEqual(gbk.length(0xd6), 2)
        XCTAssertEqual(gbk.cid(0xd6d0), 4559)
        let child = try CIDEncoding(Data("/UniGB-UCS2-V usecmap 1 begincidchar <4e2d> 99 endcidchar".utf8))
        XCTAssertTrue(child.vertical)
        XCTAssertTrue(child.inherited)
        XCTAssertEqual(child.cid(0x4e2d), 99)
        XCTAssertEqual(child.cid(0x6587), 3795)
        XCTAssertEqual(try PredefinedCMap.encoding("UniGB-UCS2-V").cid(0x4e2d), 4559)
        XCTAssertThrowsError(try PredefinedCMap.encoding("../UniGB-UCS2-H"))
        XCTAssertThrowsError(try CIDEncoding(Data("/GBK-EUC-H usecmap 1 begincodespacerange <81> <81> endcodespacerange".utf8)))
    }

    @MainActor func testPartialToUnicodeRoundTrip() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        var gids = [String](repeating: "0000", count: 4560)
        gids[4559] = "0024"
        gids[3795] = "0025"
        let hex = gids.joined() + ">"
        func sample(_ encoding: String, _ first: String, _ second: String, collection: String = "GB1",
                    child: String = "/UniGB-UTF8-H usecmap 1 begincidchar <f0a08287> 4559 endcidchar") -> Data {
            let resource = encoding == "child" ? "13 0 R" : "/" + encoding
            let unicode = "1 beginbfchar <\(second)> <0058> endbfchar"
            return fixture("BT /T 10 Tf 42 54 Td <\(first)\(second)> Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: font, extraObjects: [
                    """
                    << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding \(resource) /ToUnicode 12 0 R
                    /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT /DW 600 /CIDToGIDMap 11 0 R
                    /CIDSystemInfo << /Registry (Adobe) /Ordering (\(collection)) /Supplement 5 >>
                    /FontDescriptor << /Type /FontDescriptor /FontName /ArialMT /Flags 4 /FontBBox [-665 -325 2000 1040]
                    /ItalicAngle 0 /Ascent 905 /Descent -212 /CapHeight 716 /StemV 80 /FontFile2 7 0 R >> >>] >>
                    """,
                    "<< /Filter /ASCIIHexDecode /Length \(hex.utf8.count) >>\nstream\n\(hex)\nendstream",
                    "<< /Length \(unicode.utf8.count) >>\nstream\n\(unicode)\nendstream",
                    "<< /Length \(child.utf8.count) >>\nstream\n\(child)\nendstream"
                ])
        }
        for (key, a, b, first) in [("Identity-H", "11cf", "0ed3", "中"), ("GBK-EUC-H", "d6d0", "cec4", "中"),
                                   ("UniGB-UCS2-V", "4e2d", "6587", "中"), ("child", "f0a08287", "e69687", "𠂇")] {
            let data = sample(key, a, b)
            let original = first + "X"
            let reader = try PDFReadingDocument(data: data)
            let hits = try await reader.find(original)
            XCTAssertEqual(hits.count, 1, key)
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            XCTAssertEqual(runs.map(\.text), [original], key)
            try await editor.correct(XCTUnwrap(runs.first), text: "X" + first)
            let saved = await editor.data
            XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [37, 36], key)
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "X" + first, key)
            let reopened = try PDFEditingDocument(data: saved)
            let edited = try await reopened.bodyRuns(page: 1)
            try await reopened.correct(XCTUnwrap(edited.first), text: original)
            let again = await reopened.data
            XCTAssertEqual(try PDFReadingSnapshot(data: again).text(1).text, original, key)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("partial-\(key).pdf"))
            }
        }
        let unknown = sample("Identity-H", "11cf", "0ed3", collection: "Identity")
        let missing = sample("child", "41", "42", child: """
            1 begincodespacerange <41> <42> endcodespacerange
            1 beginnotdefchar <41> 4559 endnotdefchar
            1 begincidchar <42> 3795 endcidchar
            """)
        for data in [unknown, missing] {
            XCTAssertFalse(try PDFReadingSnapshot(data: data).text(1).text.contains("中"))
        }
    }

    @MainActor func testPredefinedCIDEditingWithoutToUnicode() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        // Synthetic subset maps the two Chinese CIDs to distinct known outlines.
        var gids = [String](repeating: "0000", count: 22355)
        gids[22354] = "0027"
        gids[22048] = "0026"
        gids[4559] = "0024"
        gids[3795] = "0025"
        let hex = gids.joined() + ">"
        func sample(_ encoding: String, _ codes: String, override: Bool = false, inherited: Bool = false) -> Data {
            let child = "/UniGB-UTF8-H usecmap 1 begincidchar <f0a08287> 4559 endcidchar"
            let resource = inherited ? "13 0 R" : "/" + encoding
            let unicode = "1 beginbfrange <4e2d> <4e2d> <0041> endbfrange 1 beginbfchar <6587> <0042> endbfchar"
            return fixture("BT /T 10 Tf 42 54 Td <\(codes)> Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: font, extraObjects: [
                    """
                    << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding \(resource) \(override ? "/ToUnicode 12 0 R" : "")
                    /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT /DW 600 /CIDToGIDMap 11 0 R
                    /CIDSystemInfo << /Registry (Adobe) /Ordering (GB1) /Supplement 5 >>
                    /FontDescriptor << /Type /FontDescriptor /FontName /ArialMT /Flags 4 /FontBBox [-665 -325 2000 1040]
                    /ItalicAngle 0 /Ascent 905 /Descent -212 /CapHeight 716 /StemV 80 /FontFile2 7 0 R >> >>] >>
                    """,
                    "<< /Filter /ASCIIHexDecode /Length \(hex.utf8.count) >>\nstream\n\(hex)\nendstream",
                    "<< /Length \(unicode.utf8.count) >>\nstream\n\(unicode)\nendstream",
                    "<< /Length \(child.utf8.count) >>\nstream\n\(child)\nendstream"
                ])
        }
        let mixed = sample("GBK2K-H", "81308436d6d0")
        XCTAssertEqual(try program(mixed).glyphs.map { $0.id.value }, [39, 36])
        XCTAssertEqual(try PDFReadingSnapshot(data: mixed).text(1).text, "¥中")
        let mixedEditor = try PDFEditingDocument(data: mixed)
        let mixedRuns = try await mixedEditor.bodyRuns(page: 1)
        try await mixedEditor.correct(XCTUnwrap(mixedRuns.first), text: "中¥")
        let mixedSaved = await mixedEditor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: mixedSaved).text(1).text, "中¥")
        XCTAssertEqual(try program(mixedSaved).glyphs.map { $0.id.value }, [36, 39])
        _ = try await PDFMetalDocument(data: mixedSaved).pageImage(page: 1, width: 160)
        for (key, codes) in [("UniGB-UCS2-H", "4e2d6587"), ("UniGB-UCS2-V", "4e2d6587"),
                             ("GBK-EUC-H", "d6d0cec4"), ("GBK2K-H", "d6d0cec4"), ("Identity-H", "11cf0ed3")] {
            let data = sample(key, codes)
            XCTAssertEqual(try program(data).glyphs.map { $0.id.value }, [36, 37], key)
            let reader = try PDFReadingDocument(data: data)
            let matches = try await reader.find("中文")
            XCTAssertEqual(matches.count, 1, key)
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "文中")
            let saved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "文中", key)
            XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [37, 36], key)
            _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 160)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("named-\(key).pdf"))
            }
        }
        for (key, codes) in [("UniGB-UTF8-H", "f0a08287e69687"), ("UniGB-UTF16-V", "d840dc876587"),
                             ("UniGB-UTF32-H", "0002008700006587"), ("inherited", "f0a08287e69687")] {
            let inherited = key == "inherited"
            let data = sample(key, codes, inherited: inherited)
            let rareID: UInt32 = inherited ? 36 : 38
            XCTAssertEqual(try program(data).glyphs.map { $0.id.value }, [rareID, 37], key)
            let hits = try await PDFReadingDocument(data: data).find("\u{20087}文")
            XCTAssertEqual(hits.count, 1, key)
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "文\u{20087}")
            let saved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "文\u{20087}", key)
            XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [37, rareID], key)
            _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 160)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("utf-\(key).pdf"))
            }
        }
        let explicit = sample("UniGB-UCS2-H", "4e2d6587", override: true)
        XCTAssertEqual(try PDFReadingSnapshot(data: explicit).text(1).text, "AB")
        XCTAssertThrowsError(try program(sample("UniJIS-UCS2-H", "4e2d6587")))
    }

    func testNamedIdentityBaseAndLocalCMapConflicts() throws {
        let identity = try CIDEncoding(Data("/Identity-V usecmap 1 begincidchar <0001> 17 endcidchar".utf8))
        XCTAssertTrue(identity.vertical)
        XCTAssertEqual(identity.cid(1), 17)
        XCTAssertEqual(identity.cid(2), 2)
        XCTAssertEqual(identity.length(0), 2)
        XCTAssertNil(identity.cid(CIDEncoding.single + 1))
        let horizontal = try CIDEncoding(layers: [.init(bytes: Data(), writingMode: 0,
            parentName: "Identity-V", hasParentStream: false)])
        XCTAssertFalse(horizontal.vertical)
        for source in ["/Missing usecmap", "/Identity-H usecmap /Identity-V usecmap",
                       "/Identity-H usecmap 1 begincodespacerange <01> <02> endcodespacerange",
                       "/Identity-H usecmap 1 begincidchar <41> 3 endcidchar"] {
            XCTAssertThrowsError(try CIDEncoding(Data(source.utf8)), source)
        }
        XCTAssertThrowsError(try UnicodeMap(Data("/Identity-H usecmap".utf8), width: 2))
        XCTAssertThrowsError(try UnicodeMap(Data("2 beginbfchar <01> <0041> <01> <0042> endbfchar".utf8), width: 1))
    }

    #if os(macOS)
    @MainActor func testVerticalCIDOriginsSelectionAndEditing() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let metrics = "/DW2 [900 -1200] /W2 [36 [-1000 250 800] 37 37 -1100 500 700]"
        func sample(_ mode: String, _ content: String, geometry: String, rotation: Int = 0,
                    identityBase: Bool = false) -> Data {
            let embedded = mode == "11 0 R" && !identityBase
            let encoding = identityBase ? "/Identity-V usecmap 1 begincidchar <0025> 38 endcidchar"
                : "begincmap /WMode 1 def 1 begincodespacerange <20> <7F> endcodespacerange 1 begincidrange <41> <43> 36 endcidrange endcmap"
            let unicode = embedded ? "1 beginbfrange <41> <43> <0041> endbfrange"
                                   : "1 beginbfrange <0024> <0026> <0041> endbfrange"
            return fixture("BT /T 10 Tf 80 Tz 1 Tc 1 Ts \(content) ET", rotation: rotation,
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: font, extraObjects: [
                    """
                    << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding \(mode) /ToUnicode 12 0 R
                    /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT /DW 600 \(geometry)
                    /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                    /FontDescriptor << /Type /FontDescriptor /FontName /ArialMT /Flags 4 /FontBBox [-665 -325 2000 1040]
                    /ItalicAngle 0 /Ascent 905 /Descent -212 /CapHeight 716 /StemV 80 /FontFile2 7 0 R >> >>] >>
                    """,
                    "<< /Length \(encoding.utf8.count) >>\nstream\n\(encoding)\nendstream",
                    "<< /Length \(unicode.utf8.count) >>\nstream\n\(unicode)\nendstream"
                ])
        }
        let control = sample("/Identity-H", "42 54 Td <0024> Tj -2 -9 Td <0025> Tj 1.6 -12 Td <0026> Tj 0.4 -10 Td <0024> Tj", geometry: "")
        let inherited = sample("11 0 R", "44 62 Td <00240025> Tj", geometry: "", identityBase: true)
        let editor = try PDFEditingDocument(data: inherited)
        let targets = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(targets.first), text: "BA")
        let flattened = await editor.data
        XCTAssertEqual(try program(flattened).glyphs.map { $0.id.value }, [38, 36])
        XCTAssertLessThan(flattened.count - inherited.count, 8192)
        let quoted = sample("/Identity-V", "44 62 Td 15 TL <0024> Tj 1 .25 <0025> \" <0026> Tj <0024> '", geometry: metrics)
        let movable = try PDFEditingDocument(data: quoted)
        let objects = try await movable.pageObjects(page: 1)
        XCTAssertEqual(objects.count, 4)
        guard objects.count == 4 else { return }
        try await movable.moveObjects([objects[1]], by: CGSize(width: 4, height: 2))
        let prior = try program(quoted)
        let movedQuote = try program(await movable.data)
        for (i, glyph) in movedQuote.glyphs.enumerated() {
            XCTAssertEqual(glyph.transform.tx, prior.glyphs[i].transform.tx + (i == 1 ? 4 : 0), accuracy: 0.00001)
            XCTAssertEqual(glyph.transform.ty, prior.glyphs[i].transform.ty + (i == 1 ? 2 : 0), accuracy: 0.00001)
        }
        let defaults = try program(sample("/Identity-V", "44 62 Td <00240025> Tj", geometry: ""))
        XCTAssertEqual(defaults.glyphs[0].transform.tx, 33.6, accuracy: 0.00001)
        XCTAssertEqual(defaults.glyphs[0].transform.ty, 15.8, accuracy: 0.00001)
        XCTAssertEqual(defaults.glyphs[1].transform.ty, 24.8, accuracy: 0.00001)
        let reference = try program(control)
        let image = try await PDFMetalDocument(data: control).pageImage(page: 1, width: 320)
        let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
        for mode in ["/Identity-V", "11 0 R"] {
            let content = mode == "/Identity-V" ? "44 62 Td [<0024> 100 <00250026>] TJ <0024> Tj"
                                                : "44 62 Td [(A) 100 (BC)] TJ (A) Tj"
            let data = sample(mode, content, geometry: metrics)
            let parsed = try program(data)
            XCTAssertEqual(parsed.glyphs.count, 4)
            for (got, expected) in zip(parsed.glyphs, reference.glyphs) {
                XCTAssertEqual(got.id, expected.id)
                XCTAssertEqual(got.transform.tx, expected.transform.tx, accuracy: 0.00001)
                XCTAssertEqual(got.transform.ty, expected.transform.ty, accuracy: 0.00001)
            }
            let rendered = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            XCTAssertEqual(try XCTUnwrap(rendered.dataProvider?.data) as Data, pixels)
            for angle in [0, 90, 180, 270] {
                let rotated = sample(mode, content, geometry: metrics, rotation: angle)
                let reader = try PDFReadingDocument(data: rotated)
                let hits = try await reader.find("ABCA")
                let hit = try XCTUnwrap(hits.first)
                let pieces = try await reader.selection(from: hit.start, to: hit.end)
                let quads = pieces.flatMap(\.quads)
                XCTAssertEqual(quads.count, 4)
                let geometry = try program(rotated).geometry
                for (quad, glyph) in zip(quads, reference.glyphs) {
                    let box = quad.points.map { $0.applying(geometry.userToPage.inverted()) }
                    XCTAssertEqual(box[0].x, box[1].x, accuracy: 0.00001)
                    XCTAssertGreaterThan(box[0].y, box[1].y)
                    XCTAssertEqual(box[3].x, glyph.transform.tx + 8, accuracy: 0.00001)
                }
            }
            let moving = try PDFEditingDocument(data: data)
            let objects = try await moving.pageObjects(page: 1)
            XCTAssertEqual(objects.count, 2)
            try await moving.moveObjects([XCTUnwrap(objects.first)], by: CGSize(width: 5, height: 2))
            let moved = try program(await moving.data)
            XCTAssertEqual(moved.glyphs.first?.transform.tx, parsed.glyphs[0].transform.tx + 5)
            XCTAssertEqual(moved.glyphs.first?.transform.ty, parsed.glyphs[0].transform.ty + 2)
            XCTAssertEqual(moved.glyphs.last?.transform, parsed.glyphs.last?.transform)
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.replaceBodyText([(run: XCTUnwrap(runs.first), text: "B")])
            let saved = await editor.data
            let changed = try program(saved)
            XCTAssertEqual(changed.glyphs.map { $0.id.value }, [37, 36])
            XCTAssertEqual(changed.glyphs.last?.transform, parsed.glyphs.last?.transform)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let file = mode == "/Identity-V" ? "vertical-identity.pdf" : "vertical-map.pdf"
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
            }
        }
        for invalid in ["/DW2 [800]", "/W2 [36 [1 2]]", "/W2 [36 35 -1000 500 880]",
                        "/W2 [36 [-1000 0 0] 36 37 -1000 500 880]"] {
            XCTAssertThrowsError(try program(sample("/Identity-V", "44 62 Td <0024> Tj", geometry: invalid)))
        }
    }

    @MainActor func testCIDSubfontMatrices() async throws {
        // Two copies of the same 100 x 500 mark. Sparse CIDs 10 and 20
        // select glyphs 1 and 2, which use different font dictionaries.
        func font(_ selection: [UInt8], explicit: Bool) -> Data {
            func index(_ entries: [[UInt8]]) -> [UInt8] {
                var result: [UInt8] = [0, UInt8(entries.count), 1, 1]
                for entry in entries { result.append(result.last! + UInt8(entry.count)) }
                return result + entries.flatMap { $0 }
            }
            func number(_ value: Int) -> [UInt8] { [28, UInt8(value >> 8), UInt8(truncatingIfNeeded: value)] }
            let header = [UInt8](arrayLiteral: 1, 0, 4, 1) + index([Array("TwoFD".utf8)])
            let strings = index([Array("Adobe".utf8), Array("Identity".utf8)]) + [0, 0]
            let charset: [UInt8] = [0, 0, 10, 0, 20]
            let mark: [UInt8] = [139, 139, 21, 239, 248, 136, 39, 6, 14]
            let shapes = index([[14], mark, mark])
            func top(_ base: Int) -> [UInt8] {
                var fields: [UInt8] = [248, 27, 248, 28, 139, 12, 30, 160, 12, 34]
                if explicit { fields += [30, 0x2c, 0x3f, 139, 139, 30, 0x1c, 0x3f, 139, 139, 12, 7] }
                fields += number(base) + [15]
                fields += number(base + charset.count) + [17]
                let select = base + charset.count + shapes.count
                fields += number(select) + [12, 37]
                fields += number(select + selection.count) + [12, 36]
                return index([fields])
            }
            // Top [.002 0 0 .001 0 0] and local [.5 0 0 1 50 0],
            // or only a local [.0005 0 0 .001 .05 0].
            let local: [UInt8] = explicit
                ? [30, 0x0a, 0x5f, 139, 139, 140, 189, 139, 12, 7]
                : [30, 0x5c, 0x4f, 139, 139, 30, 0x1c, 0x3f, 30, 0x5c, 0x2f, 139, 12, 7]
            let base = header.count + top(0).count + strings.count
            var bytes = header + top(base) + strings
            bytes += charset + shapes + selection
            let end = bytes.count + index([[139, 28, 0, 0, 18], local + [139, 28, 0, 0, 18]]).count
            let emptyPrivate = [UInt8(139)] + number(end) + [18]
            bytes += index([emptyPrivate, local + emptyPrivate])
            return Data(bytes)
        }
        func sample(_ bytes: Data, mode: Int) -> Data {
            let hex = bytes.map { String(format: "%02X", $0) }.joined() + ">"
            let map = "2 beginbfchar <000A> <0041> <0014> <0042> endbfchar"
            let paint = mode == 7 ? "0 g 8 10 80 60 re f" : ""
            return fixture("BT /T 20 Tf \(mode) Tr 12 42 Td <000A0014000A> Tj ET \(paint)",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", extraObjects: [
                    """
                    << /Type /Font /Subtype /Type0 /BaseFont /TwoFD /Encoding /Identity-H /ToUnicode 12 0 R
                    /DescendantFonts [<< /Type /Font /Subtype /CIDFontType0 /BaseFont /TwoFD /DW 600
                    /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                    /FontDescriptor << /Type /FontDescriptor /FontName /TwoFD /Flags 4 /FontBBox [0 0 200 500]
                    /Ascent 500 /Descent 0 /CapHeight 500 /StemV 80 /ItalicAngle 0 /FontFile3 11 0 R >> >>] >>
                    """,
                    "<< /Subtype /CIDFontType0C /Length \(hex.utf8.count) /Filter /ASCIIHexDecode >>\nstream\n\(hex)\nendstream",
                    "<< /Length \(map.utf8.count) >>\nstream\n\(map)\nendstream"
                ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let dense: [UInt8] = [0, 0, 0, 1]
        let ranged: [UInt8] = [3, 0, 2, 0, 0, 0, 0, 2, 1, 0, 3]
        for explicit in [false, true] {
            let rects = explicit ? "12 42 4 10 re 26 42 2 10 re 36 42 4 10 re f"
                                 : "12 42 2 10 re 25 42 1 10 re 36 42 2 10 re f"
            let reference = try await pixels(fixture(rects))
            for selection in [dense, ranged] {
                let bytes = font(selection, explicit: explicit)
                for mode in [0, 7] {
                    let data = sample(bytes, mode: mode)
                    XCTAssertEqual(try program(data).glyphs.map { $0.id.value }, [1, 2, 1])
                    let rendered = try await pixels(data)
                    XCTAssertEqual(rendered, reference, "top \(explicit), selection \(selection[0]), mode \(mode)")
                }
            }
        }
        let data = sample(font(ranged, explicit: true), mode: 0)
        XCTAssertEqual(try PDFReadingSnapshot(data: data).text(1).text, "ABA")
        let edit = try PDFEditingDocument(data: data)
        let runs = try await edit.bodyRuns(page: 1)
        try await edit.correct(XCTUnwrap(runs.first), text: "BAB")
        let saved = await edit.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BAB")
        let result = try await pixels(saved)
        let target = try await pixels(fixture("14 42 2 10 re 24 42 4 10 re 38 42 2 10 re f"))
        XCTAssertEqual(result, target)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("cid-subfonts.pdf"))
        }
        let invalid: [[UInt8]] = [[0, 0, 0, 2], [3, 0, 1, 0, 1, 0, 0, 3], [3, 0, 1, 0, 0, 0, 0, 2], [4]]
        for selection in invalid {
            var parser = CIDFont(data: font(selection, explicit: true))
            XCTAssertThrowsError(try parser.unpack())
        }
    }

    @MainActor func testOpenTypeSparseCIDOutlinesOnSamples() async throws {
        guard let source = ProcessInfo.processInfo.environment["PDF_PRINT_SAMPLES"] else {
            throw XCTSkip("PDF_PRINT_SAMPLES not set")
        }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: source),
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "pdf" }
        var tested = 0
        for file in files {
            let doc = try XCTUnwrap(CGPDFDocument(file as CFURL))
            let page = try XCTUnwrap(doc.page(at: 1)?.dictionary)
            guard let resources = dict(page, "Resources"), let fonts = dict(resources, "Font") else { continue }
            var subsets = [CGPDFStreamRef]()
            CGPDFDictionaryApplyBlock(fonts, { _, raw, _ in
                var font: CGPDFDictionaryRef?, cid: CGPDFDictionaryRef?
                if CGPDFObjectGetValue(raw, .dictionary, &font), let font,
                   let array = list(font, "DescendantFonts"), CGPDFArrayGetDictionary(array, 0, &cid), let cid,
                   let descriptor = dict(cid, "FontDescriptor"), let file = stream(descriptor, "FontFile3"),
                   let fields = CGPDFStreamGetDictionary(file), PDFCoreTests.name(fields, "Subtype") == "CIDFontType0C" {
                    subsets.append(file)
                }
                return true
            }, nil)
            defer { withExtendedLifetime(doc) {} }
            for subset in subsets {
                var cff = try CIDFont(data: decoded(subset))
                let (otf, map) = try cff.unpack()
                guard let entry = map?.filter({ $0.key != $0.value && $0.value != 0 }).min(by: { $0.key < $1.key }) else { continue }
                let code = String(format: "%04X", entry.key)
                let data = fixture("BT /T 20 Tf 12 42 Td <\(code)> Tj ET",
                    annotation: "/Resources << /Font << /T 10 0 R >> >>", font: otf, openType: true, extraObjects: [
                        """
                        << /Type /Font /Subtype /Type0 /BaseFont /Subset /Encoding /Identity-H
                        /DescendantFonts [<< /Type /Font /Subtype /CIDFontType0 /BaseFont /Subset /DW 1000
                        /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                        /FontDescriptor << /Ascent 900 /Descent -100 /FontFile3 7 0 R >> >>] >>
                        """
                    ])
                XCTAssertEqual(try program(data).glyphs.first?.id.value, UInt32(entry.value))
                _ = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
                tested += 1
                break
            }
        }
        XCTAssertGreaterThan(tested, 0)
        print("Verified OpenType sparse CID mapping on \(tested) sample subsets")
    }

    private func quartz(_ data: Data) throws -> Data {
        let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: data as CFData)!))
        let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 240, bitsPerComponent: 8,
            bytesPerRow: 1280, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 4, y: 4)
        context.translateBy(x: -8, y: -10)
        context.drawPDFPage(try XCTUnwrap(doc.page(at: 1)))
        return Data(bytes: context.data!, count: 1280 * 240)
    }

    // Quartz also reads these ToUnicode streams during raster comparisons.
    private func twoByteToUnicode(_ mappings: String) -> String {
        """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        /CMapName /PDFTest-UCS def
        /CMapType 2 def
        1 begincodespacerange <0000> <FFFF> endcodespacerange
        \(mappings)
        endcmap
        CMapName currentdict /CMap defineresource pop
        end end
        """
    }

    @MainActor func testCFF2VariableOutlinesAndEditing() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        // Synthetic variable font, post format 3. A is a triangle whose apex
        // rises from 700 to 800 along wght. B is a rectangle at both weights.
        let bytes = try Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/PDFVariableCFF2.otf"))
        let table = try CIDFont.openTypeTable(bytes)
        let start = try XCTUnwrap(bytes.range(of: table)).lowerBound
        for (offset, value) in [(0, 1), (2, 0), (3, 255), (51, 4), (52, 0), (53, 2), (55, 255)] {
            var broken = bytes
            broken[start + offset] = UInt8(value)
            XCTAssertThrowsError(try CIDFont.openTypeTable(broken), "byte \(offset)")
        }
        let descriptor = """
            /FontDescriptor << /Type /FontDescriptor /FontName /PDFTest-Regular /Flags 32
            /FontBBox [0 0 600 800] /ItalicAngle 0 /Ascent 800 /Descent -200
            /CapHeight 700 /StemV 80 /FontFile3 7 0 R >>
            """
        func sample(_ kind: String) -> Data {
            let simple = kind == "Type1"
            let mapping = kind == "CIDFontType2" ? "/CIDToGIDMap 12 0 R" : ""
            let font = simple ? """
                << /Type /Font /Subtype /Type1 /BaseFont /PDFTest-Regular /Encoding
                << /BaseEncoding /WinAnsiEncoding /Differences [65 /B /A] >>
                /FirstChar 65 /LastChar 66 /Widths [600 600] \(descriptor) >>
                """ : """
                << /Type /Font /Subtype /Type0 /BaseFont /PDFTest-Regular /Encoding /Identity-H /ToUnicode 11 0 R
                /DescendantFonts [<< /Type /Font /Subtype /\(kind) /BaseFont /PDFTest-Regular /DW 600
                /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                \(mapping) \(descriptor) >>] >>
                """
            let map = twoByteToUnicode("1 beginbfrange <0001> <0002> <0041> endbfrange")
            return fixture("BT /T 20 Tf 12 42 Td \(simple ? "(AB)" : "<00020001>") Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: bytes, openType: true, extraObjects: [
                    font, "<< /Length \(map.utf8.count) >>\nstream\n\(map)\nendstream",
                    "<< /Filter /ASCIIHexDecode /Length 13 >>\nstream\n000000020001>\nendstream"
                ])
        }
        func aliases(_ font: Data) -> Data {
            let unicode = "3 beginbfchar <41> <0042> <42> <0041> <43> <0058> endbfchar"
            return fixture("BT /T 20 Tf 12 42 Td (AB) Tj (C) Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: font, openType: true, extraObjects: [
                    """
                    << /Type /Font /Subtype /Type1 /BaseFont /PDFTest-Regular /ToUnicode 11 0 R
                    /Encoding << /BaseEncoding /WinAnsiEncoding /Differences 12 0 R /Custom /Keep >>
                    /FirstChar 65 /LastChar 67 /Widths [600 600 600] \(descriptor) >>
                    """,
                    "<< /Length \(unicode.utf8.count) >>\nstream\n\(unicode)\nendstream",
                    "[65 /B /uni0041 67 /A 90 /Un#23used]"
                ])
        }
        let aliased = aliases(bytes)
        let aliasEditor = try PDFEditingDocument(data: aliased)
        let aliasRuns = try await aliasEditor.bodyRuns(page: 1)
        XCTAssertEqual(aliasRuns.map(\.text), ["BA", "X"])
        try await aliasEditor.correct(XCTUnwrap(aliasRuns.first), text: "AB")
        let aliasSave = await aliasEditor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: aliasSave).text(1).text, "ABX")
        XCTAssertEqual(try program(aliasSave).glyphs.map { $0.id.value }, [1, 2, 1])
        let reopened = try PDFEditingDocument(data: aliasSave)
        let targets = try await reopened.bodyRuns(page: 1)
        try await reopened.replaceBodyText([(XCTUnwrap(targets.first), "BA")])
        let restored = await reopened.data
        XCTAssertEqual(try PDFReadingSnapshot(data: restored).text(1).text, "BAX")
        let originalImage = try await PDFMetalDocument(data: aliased).pageImage(page: 1, width: 320)
        let restoredImage = try await PDFMetalDocument(data: restored).pageImage(page: 1, width: 320)
        XCTAssertEqual(try XCTUnwrap(originalImage.dataProvider?.data) as Data,
                       try XCTUnwrap(restoredImage.dataProvider?.data) as Data)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try aliasSave.write(to: URL(fileURLWithPath: dir).appendingPathComponent("cff2-alias.pdf"))
        }

        // Replace the fixture's cmap with format 4 mapping both A and B to GID 1.
        // Equal outlines do not make distinct scalars interchangeable.
        var shared = bytes
        let directory = try XCTUnwrap(bytes.range(of: Data("cmap".utf8))).lowerBound
        let cmap: [UInt16] = [0, 1, 3, 1, 0, 12, 4, 36, 0, 4, 4, 1, 0,
                              66, 65535, 0, 65, 65535, 0, 1, 4, 0, 1, 1]
        for (index, value) in [(8, shared.count), (12, cmap.count * 2)] {
            withUnsafeBytes(of: UInt32(value).bigEndian) {
                shared.replaceSubrange((directory + index)..<(directory + index + 4), with: $0)
            }
        }
        for word in cmap { withUnsafeBytes(of: word.bigEndian) { shared.append(contentsOf: $0) } }
        let sharedData = aliases(shared)
        XCTAssertEqual(try program(sharedData).glyphs.map { $0.id.value }, [1, 1, 1])
        let sharedEditor = try PDFEditingDocument(data: sharedData)
        let sharedRuns = try await sharedEditor.bodyRuns(page: 1)
        try await sharedEditor.correct(XCTUnwrap(sharedRuns.first), text: "AB")
        let sharedSave = await sharedEditor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: sharedSave).text(1).text, "ABX")
        XCTAssertEqual(sharedSave.ranges(of: Data("/FontFile3".utf8)).count,
                       sharedData.ranges(of: Data("/FontFile3".utf8)).count)

        for kind in ["Type1", "CIDFontType0", "CIDFontType2"] {
            let data = sample(kind)
            let reversed = kind == "CIDFontType2"
            XCTAssertEqual(try program(data).glyphs.map { $0.id.value }, reversed ? [1, 2] : [2, 1])
            let reader = try PDFReadingDocument(data: data)
            let hits = try await reader.find("BA")
            XCTAssertEqual(hits.count, 1)
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "AB")
            let saved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "AB")
            XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, reversed ? [2, 1] : [1, 2])
            if kind == "Type1" {
                let doc = try PDFDocumentRef(data: data)
                let page = try XCTUnwrap(doc.page(at: 1))
                let resources = try XCTUnwrap(dict(ResourceDict.stored(page.dictionary), "Resources"))
                let fonts = try XCTUnwrap(dict(resources, "Font"))
                let original = try PageFont(XCTUnwrap(dict(fonts, "T")), page: .stored(page))
                let named = try XCTUnwrap(original.namedCFF2()).bytes
                XCTAssertEqual(try CIDFont.openTypeTable(named), table)
                XCTAssertNotEqual(named, bytes)
                if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try named.write(to: URL(fileURLWithPath: dir).appendingPathComponent("cff2-named.otf"))
                }
            }
            let raster = try quartz(saved)
            XCTAssertGreaterThan(raster.filter { $0 != 0 }.count, 1000, kind)
            XCTAssertEqual(raster[(66 * 320 + 25) * 4 + 3], reversed ? 255 : 0, kind)
            XCTAssertEqual(raster[(66 * 320 + 73) * 4 + 3], reversed ? 0 : 255, kind)
            let repeatEdit = try PDFEditingDocument(data: saved)
            let lines = try await repeatEdit.bodyRuns(page: 1)
            try await repeatEdit.replaceBodyText([(XCTUnwrap(lines.first), "BA")])
            let next = await repeatEdit.data
            XCTAssertEqual(try PDFReadingSnapshot(data: next).text(1).text, "BA")
            XCTAssertEqual(try program(next).glyphs.map { $0.id.value }, reversed ? [1, 2] : [2, 1])
            XCTAssertEqual(try quartz(next)[(66 * 320 + 25) * 4 + 3], reversed ? 0 : 255, kind)
            let tile = try await PDFMetalDocument(data: saved).render(page: 1, pixels: CGSize(width: 320, height: 240))
            func intensity(_ x: Int, _ y: Int) -> UInt8 {
                var pixel = [UInt8](repeating: 0, count: 4)
                tile.texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
                return pixel[0]
            }
            XCTAssertEqual(intensity(40, 50), 255, "default wght")
            XCTAssertEqual(intensity(40, 80), 0)
            XCTAssertEqual(intensity(25, 66), reversed ? 0 : 255)
            XCTAssertEqual(intensity(73, 66), reversed ? 255 : 0)
            let redacted = try PDFRedactedCopy(source: saved, pageCount: 1,
                regions: [1: [CGRect(x: 12, y: 42, width: 11, height: 14)]], style: .blackout, resolution: .native)
            let rebuilt = try program(redacted.data)
            XCTAssertTrue(rebuilt.glyphs.isEmpty)
            XCTAssertTrue(rebuilt.resources.images.isEmpty)
            XCTAssertNil(redacted.data.range(of: bytes))
            _ = try await PDFMetalDocument(data: redacted.data).pageImage(page: 1, width: 320)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("cff2-\(kind).pdf"))
            }
        }
    }

    @MainActor func testMacExpertEncoding() async throws {
        XCTAssertEqual(CFFExpert.macNames.count, 165)
        XCTAssertEqual(Set(CFFExpert.macNames.values), Set(CFFExpert.names.values))
        XCTAssertNil(CFFExpert.macNames[65])
        XCTAssertEqual(CFFExpert.macNames[35], "centoldstyle")
        XCTAssertEqual(CFFExpert.macNames[251], "Ringsmall")

        func sample(_ encoding: String) -> Data {
            func body(_ path: String) -> String {
                let content = "6 0 0 0 5 7 d1 " + path
                return "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
            }
            return fixture("BT /T 20 Tf 16 30 Td (GH) Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", extraObjects: [
                    """
                    << /Type /Font /Subtype /Type3 /Name /T /FontBBox [0 -2 6 7]
                    /FontMatrix [.1 0 0 .1 0 0] /Encoding \(encoding)
                    /CharProcs << /onequarter 11 0 R /onehalf 12 0 R >>
                    /FirstChar 71 /LastChar 72 /Widths [6 6] /Resources << >> >>
                    """,
                    body("0 0 1 7 re f"), body("0 0 5 7 re f")
                ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let page = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(page.dataProvider?.data) as Data
        }
        let source = sample("/MacExpertEncoding")
        XCTAssertEqual(try PDFReadingSnapshot(data: source).text(1).text, "¼½")
        let override = sample("<< /BaseEncoding /MacExpertEncoding /Differences [71 /onehalf] >>")
        XCTAssertEqual(try PDFReadingSnapshot(data: override).text(1).text, "½½")
        let editor = try PDFEditingDocument(data: source)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "½¼")
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "½¼")
        let image = try await pixels(saved)
        let original = try await pixels(source)
        let reference = try await pixels(sample("<< /Differences [71 /onehalf /onequarter] >>"))
        XCTAssertNotEqual(image, original)
        XCTAssertEqual(image, reference)
    }

    @MainActor func testCFFExpertEncoding() async throws {
        XCTAssertEqual(CFFExpert.names.count, 165)
        XCTAssertEqual(Set(CFFExpert.names.values), Set(CFFExpert.text.keys))
        XCTAssertNil(CFFExpert.names[35])
        XCTAssertEqual(CFFExpert.names[49], "oneoldstyle")
        XCTAssertEqual(CFFExpert.names[255], "Ydieresissmall")
        XCTAssertEqual(SimpleGlyphNames.text("oneoldstyle"), "1")
        XCTAssertEqual(SimpleGlyphNames.text("Ydieresissmall"), "Ÿ")
        XCTAssertEqual(SimpleGlyphNames.text("twothirds"), "⅔")
        // Minimal CFF1 with a custom charset (Asmall, Bsmall, Csmall),
        // ExpertEncoding and three distinct, equal-advance test marks.
        var font = Data([1, 0, 4, 1, 0, 1, 1, 1, 7]) + Data("Expert".utf8)
        font.append(contentsOf: [
            0, 1, 1, 1, 10, 172, 15, 140, 16, 179, 17, 139, 215, 18,
            0, 0, 0, 0, 0, 1, 18, 1, 19, 1, 20,
            0, 4, 1, 1, 2, 11, 20, 29, 14
        ])
        for width: UInt8 in [50, 80, 100] {
            font.append(contentsOf: [139, 139, 21, 139 + width, 248, 136, 139 - width, 6, 14])
        }
        XCTAssertEqual(font.count, 76)
        func sample(_ fields: String = "", text: String = "abc") -> Data {
            let map = "3 beginbfchar <61> <0058> <62> <0059> <63> <005A> endbfchar"
            return fixture("BT /T 20 Tf 12 42 Td (\(text)) Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: font, type1C: true, extraObjects: [
                    """
                    << /Type /Font /Subtype /Type1 /BaseFont /Expert \(fields)
                    /FirstChar 97 /LastChar 99 /Widths [600 600 600]
                    /FontDescriptor << /Type /FontDescriptor /FontName /Expert /Flags 4
                    /FontBBox [0 0 100 500] /Ascent 500 /Descent 0 /CapHeight 500
                    /ItalicAngle 0 /StemV 80 /FontFile3 7 0 R >> >>
                    """,
                    "<< /Length \(map.utf8.count) >>\nstream\n\(map)\nendstream"
                ])
        }
        let original = sample()
        XCTAssertEqual(try program(original).glyphs.map { $0.id.value }, [1, 2, 3])
        XCTAssertEqual(try PDFReadingSnapshot(data: original).text(1).text, "ABC")
        let reader = try PDFReadingDocument(data: original)
        let hits = try await reader.find("ABC")
        XCTAssertEqual(hits.count, 1)
        let mac = sample("/Encoding << /BaseEncoding /MacExpertEncoding /Differences [97 /Csmall] >>")
        XCTAssertEqual(try program(mac).glyphs.map { $0.id.value }, [3, 2, 3])
        XCTAssertEqual(try PDFReadingSnapshot(data: mac).text(1).text, "CBC")
        let differences = sample("/Encoding << /Differences [97 /Csmall] >>")
        XCTAssertEqual(try program(differences).glyphs.map { $0.id.value }, [3, 2, 3])
        XCTAssertEqual(try PDFReadingSnapshot(data: differences).text(1).text, "CBC")
        let explicit = sample("/ToUnicode 11 0 R")
        XCTAssertEqual(try program(explicit).glyphs.map { $0.id.value }, [1, 2, 3])
        XCTAssertEqual(try PDFReadingSnapshot(data: explicit).text(1).text, "XYZ")
        let editor = try PDFEditingDocument(data: original)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "CAB")
        let saved = await editor.data
        XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [3, 1, 2])
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "CAB")
        func pixels(_ data: Data) async throws -> Data {
            let page = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(page.dataProvider?.data) as Data
        }
        let image = try await pixels(saved)
        let reference = try await pixels(sample("/Encoding << /BaseEncoding /StandardEncoding /Differences [97 /Csmall /Asmall /Bsmall] >>"))
        XCTAssertEqual(image, reference)
        let before = try await pixels(original)
        XCTAssertNotEqual(image, before)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("expert-type1c.pdf"))
        }
    }

    @MainActor func testIndexedOpenTypeCFFRoundTrip() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let bytes = try Data(contentsOf: root.appendingPathComponent(
            "Applications/Synomancer/Reader/ReaderMathFonts.bundle/cmunrm.otf"))
        let descriptor = """
            /FontDescriptor << /Type /FontDescriptor /FontName /CMUSerif-Roman /Flags 32
            /FontBBox [-1000 -500 2000 1200] /ItalicAngle 0 /Ascent 900 /Descent -200
            /CapHeight 690 /StemV 80 /FontFile3 7 0 R >>
            """
        func sample(_ kind: String, _ otf: Data, extra: String = "", tail: String = "",
                    reversed: Bool = false, onlyB: Bool = false, gids: String = "000000230022") -> Data {
            let simple = kind == "simple" || kind == "reference"
            let direct = kind == "direct" || kind == "type0-direct"
            let subtype = kind.hasPrefix("type0-") ? "CIDFontType0" : "CIDFontType2"
            let mapping = direct ? (kind == "direct" ? "/CIDToGIDMap /Identity" : "") : "/CIDToGIDMap 12 0 R"
            let font = simple ? """
                << /Type /Font /Subtype /\(kind == "reference" ? "Type1" : "TrueType")
                /BaseFont /CMUSerif-Roman /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /B /A \(extra)] >>
                /FirstChar 65 /LastChar 66 /Widths [750 750] \(descriptor) >>
                """ : """
                << /Type /Font /Subtype /Type0 /BaseFont /CMUSerif-Roman /Encoding /Identity-H /ToUnicode 11 0 R
                /DescendantFonts [<< /Type /Font /Subtype /\(subtype) /BaseFont /CMUSerif-Roman /DW 750
                /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                \(mapping) \(extra) \(descriptor) >>] >>
                """
            let map = twoByteToUnicode(direct
                ? "1 beginbfrange <0022> <0023> <0041> endbfrange"
                : "2 beginbfchar <0001> <0042> <0002> <0041> endbfchar")
            let codes = onlyB ? "[-750 (A)]" : simple ? (reversed ? "(BA)" : "(AB)") : direct ? "<00230022>" : "<00010002>"
            let op = onlyB ? "TJ" : "Tj"
            return fixture("BT /T 20 Tf 12 42 Td \(codes) \(op) \(tail) ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: otf, openType: true, extraObjects: [
                    font, "<< /Length \(map.utf8.count) >>\nstream\n\(map)\nendstream",
                    "<< /Filter /ASCIIHexDecode /Length \(gids.utf8.count + 1) >>\nstream\n\(gids)>\nendstream"
                ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func binding(_ data: Data, _ number: Int = 1) throws -> String {
            let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: data as CFData)!))
            let resources = try XCTUnwrap(dict(XCTUnwrap(doc.page(at: number)?.dictionary), "Resources"))
            let font = try XCTUnwrap(dict(XCTUnwrap(dict(resources, "Font")), "T"))
            if let descendants = list(font, "DescendantFonts") {
                var child: CGPDFDictionaryRef?
                XCTAssertTrue(CGPDFArrayGetDictionary(descendants, 0, &child))
                return try XCTUnwrap(PDFCoreTests.name(XCTUnwrap(child), "Subtype"))
            }
            return try XCTUnwrap(PDFCoreTests.name(font, "Subtype"))
        }
        let reference = try await pixels(sample("reference", bytes))
        let quartzReference = try quartz(sample("reference", bytes, reversed: true))
        XCTAssertGreaterThan(quartzReference.filter { $0 != 0 }.count, 1000)
        XCTAssertGreaterThan(reference.filter { $0 < 128 }.count, 200)
        for kind in ["simple", "direct", "mapped", "type0-direct", "type0-mapped"] {
            let source = sample(kind, bytes)
            XCTAssertEqual(try program(source).glyphs.map { $0.id.value }, [35, 34])
            let rendered = try await pixels(source)
            XCTAssertEqual(rendered, reference, kind)
            let reader = try PDFReadingDocument(data: source)
            let hits = try await reader.find("BA")
            XCTAssertEqual(hits.count, 1)
            let editor = try PDFEditingDocument(data: source)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "AB")
            let saved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "AB")
            XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [34, 35])
            let corrected = try await pixels(saved)
            let comparison = try await pixels(sample("reference", bytes, reversed: true))
            XCTAssertEqual(corrected, comparison, kind)
            XCTAssertEqual(try quartz(saved), quartzReference, kind)
            XCTAssertEqual(try binding(saved), kind == "simple" ? "Type1" : "CIDFontType0")
            if kind == "simple" {
                XCTAssertEqual(try binding(saved), "Type1")
                let reopened = try PDFEditingDocument(data: saved)
                let revised = try await reopened.bodyRuns(page: 1)
                try await reopened.replaceBodyText([(XCTUnwrap(revised.first), "BA")])
                let restored = try await pixels(reopened.data)
                XCTAssertEqual(restored, reference)
            }
            if kind != "simple" {
                let reopened = try PDFEditingDocument(data: saved)
                let targets = try await reopened.bodyRuns(page: 1)
                try await reopened.replaceBodyText([(XCTUnwrap(targets.first), "BA")])
                let restored = try await pixels(reopened.data)
                XCTAssertEqual(restored, reference, kind)
                let cut = CGRect(x: 12, y: 40, width: 14, height: 18)
                let erased = try PDFRedactedCopy(source: saved, pageCount: 1, regions: [1: [cut]], style: .erase).data
                let remaining = try await pixels(erased)
                // Sanitized copies emit paths. Outline a separate page containing
                // only B with a cut in the blank margin for a like-for-like control.
                let blank = CGRect(x: 80, y: 15, width: 1, height: 1)
                let control = try PDFRedactedCopy(source: sample("reference", bytes, onlyB: true),
                    pageCount: 1, regions: [1: [blank]], style: .erase).data
                let expected = try await pixels(control)
                XCTAssertEqual(remaining, expected, kind)
                XCTAssertTrue(try program(erased).glyphs.isEmpty)
                func ink(_ range: Range<Int>) -> Int {
                    (0..<120).reduce(0) { count, y in
                        let start = (320 * y + range.lowerBound) * 4
                        return count + remaining[start..<(start + range.count * 4)].filter { $0 < 255 }.count
                    }
                }
                XCTAssertEqual(ink(0..<75), 0)
                XCTAssertGreaterThan(ink(76..<136), 200)
            }
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("indexed-cff-\(kind).pdf"))
            }
        }
        // Unused codes count too. Only merge aliases with identical advances.
        for (extra, repaired) in [("/W [1 [710 710 710]]", true), ("/W [1 [710 710 850]]", false)] {
            let pair = try PDFEditingDocument(data: sample("mapped", bytes, extra: extra, gids: "0000002300220023"))
            try await pair.organize(.duplicate, page: 1, expected: pair.revision)
            let targets = try await pair.bodyRuns(page: 1)
            try await pair.correct(XCTUnwrap(targets.first), text: "AB")
            let saved = await pair.data
            XCTAssertEqual(try binding(saved), repaired ? "CIDFontType0" : "CIDFontType2")
            XCTAssertEqual(try binding(saved, 2), "CIDFontType2")
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "AB")
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(2).text, "BA")
            XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [34, 35])
        }
        // Do not reinterpret an unresolved Difference or a hidden byte
        // outside the declared width range. Page aliases remain local.
        for source in [sample("simple", bytes, extra: "67 /MissingGlyphName"),
                       sample("simple", bytes, tail: "3 Tr (C) Tj")] {
            let editor = try PDFEditingDocument(data: source)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "AB")
            let saved = await editor.data
            XCTAssertEqual(try binding(saved), "TrueType")
        }
        let pair = try PDFEditingDocument(data: sample("simple", bytes))
        try await pair.organize(.duplicate, page: 1, expected: pair.revision)
        let targets = try await pair.bodyRuns(page: 1)
        try await pair.correct(XCTUnwrap(targets.first), text: "AB")
        let shared = await pair.data
        XCTAssertEqual(try binding(shared), "Type1")
        XCTAssertEqual(try binding(shared, 2), "TrueType")
        var broken = bytes
        let maxp = try XCTUnwrap(bytes.prefix(1024).range(of: Data("maxp".utf8)))
        let offset = bytes[(maxp.lowerBound + 8)..<(maxp.lowerBound + 12)].reduce(0) { $0 * 256 + Int($1) }
        broken[offset + 5] ^= 1
        XCTAssertThrowsError(try program(sample("mapped", broken)))
        XCTAssertThrowsError(try program(sample("type0-direct", broken)))
        for gids in ["00000023FFFF", "00000023", "0000002300"] {
            XCTAssertThrowsError(try program(sample("type0-mapped", bytes, gids: gids)), gids)
        }
    }

    @MainActor func testEmbeddedCFFNamesAndOpenTypeRoundTrip() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let path = root.appendingPathComponent("Applications/Synomancer/Reader/ReaderMathFonts.bundle/cmunrm.otf")
        let otf = try Data(contentsOf: path)
        let raw = try CIDFont.openTypeTable(otf)
        XCTAssertThrowsError(try CIDFont.openTypeTable(Data(otf.prefix(24))))
        XCTAssertThrowsError(try CIDFont.openTypeTable(Data(otf.prefix(6400))))
        var truncated = CIDFont(data: Data(raw.prefix(30000)))
        XCTAssertThrowsError(try truncated.unpack(simple: true))
        var wrongType = CIDFont(data: raw)
        XCTAssertThrowsError(try wrongType.unpack())

        func sample(_ wrapped: Bool, encoding: String, custom: Data? = nil,
                    content: String = "BT /T 20 Tf 12 42 Td (ABC) Tj ET") -> Data {
            let field = encoding.isEmpty ? "" : "/Encoding \(encoding)"
            return fixture(content,
                annotation: "/Resources << /Font << /T 10 0 R >> >>",
                font: custom ?? (wrapped ? otf : raw), openType: wrapped, type1C: !wrapped, extraObjects: [
                    """
                    << /Type /Font /Subtype /Type1 /BaseFont /CMUSerif-Roman \(field)
                    /FirstChar 65 /LastChar 67 /Widths [750 750 750]
                    /FontDescriptor << /Type /FontDescriptor /FontName /CMUSerif-Roman
                    /Flags 32 /FontBBox [-1000 -500 2000 1200] /ItalicAngle 0 /Ascent 900 /Descent -200
                    /CapHeight 690 /StemV 80 /FontFile3 7 0 R >> >>
                    """
                ])
        }
        var reference: Data?
        for wrapped in [false, true] {
            let original = sample(wrapped, encoding: "/WinAnsiEncoding")
            let regular = try program(original)
            XCTAssertEqual(regular.glyphs.map { $0.id.value }, [34, 35, 36])
            let data = sample(wrapped, encoding: "<< /BaseEncoding /WinAnsiEncoding /Differences [65 /B /A] >>")
            let parsed = try program(data)
            XCTAssertEqual(parsed.glyphs.map { $0.id.value }, [35, 34, 36])
            XCTAssertEqual(parsed.glyphs.map(\.transform), regular.glyphs.map(\.transform))
            let reader = try PDFReadingSnapshot(data: data)
            XCTAssertEqual(try reader.text(1).text, "BAC")
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "ABC")
            let saved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "ABC")
            XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, [34, 35, 36])
            let image = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 320)
            let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
            XCTAssertGreaterThan(pixels.filter { $0 < 128 }.count, 200)
            if let reference { XCTAssertEqual(pixels, reference) } else { reference = pixels }
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let filename = wrapped ? "opentype-cff.pdf" : "type1c.pdf"
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent(filename))
            }
        }
        // Replace only the 19 bytes of name metadata in this fixture's
        // Top DICT, preserving every absolute offset in the CFF stream.
        var parser = CIDFont(data: raw)
        parser.offset = Int(raw[2])
        _ = try parser.singleIndex()
        let start = try parser.singleIndex().lowerBound
        var transformed = raw
        let matrix = Data([30, 0x5c, 0x4f, 139, 30, 0x2c, 0x4f, 30, 0x1c, 0x3f,
                           30, 0x0a, 0x1f, 30, 0xe0, 0xa1, 0xff, 12, 7])
        transformed.replaceSubrange(start..<(start + matrix.count), with: matrix)
        let data = sample(false, encoding: "/WinAnsiEncoding", custom: transformed)
        let normal = sample(false, encoding: "/WinAnsiEncoding")
        let originalText = try PDFReadingSnapshot(data: normal).text(1)
        let mappedText = try PDFReadingSnapshot(data: data).text(1)
        XCTAssertEqual(mappedText.text, "ABC")
        XCTAssertEqual(mappedText.clusters.map(\.quads), originalText.clusters.map(\.quads))
        func pixels(_ bytes: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: bytes).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for mode in [0, 7] {
            let end = mode == 7 ? "ET 0 g 8 10 80 60 re f" : "ET"
            let actual = sample(false, encoding: "/WinAnsiEncoding", custom: transformed,
                                content: "BT /T 20 Tf \(mode) Tr 12 42 Td (ABC) Tj \(end)")
            let expected = sample(false, encoding: "/WinAnsiEncoding", content: """
                BT /T 20 Tf \(mode) Tr .5 0 .2 1 14 40 Tm (A) Tj
                .5 0 .2 1 29 40 Tm (B) Tj .5 0 .2 1 44 40 Tm (C) Tj \(end)
                """)
            let a = try await pixels(actual), b = try await pixels(expected)
            XCTAssertGreaterThan(a.filter { $0 < 128 }.count, 200)
            XCTAssertEqual(a, b)
        }
        let editor = try PDFEditingDocument(data: data)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "CAB")
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "CAB")
        XCTAssertEqual(try program(data).glyphs.map(\.transform), try program(saved).glyphs.map(\.transform))
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("matrix-type1c.pdf"))
        }
        for digit: UInt8 in [0xdc, 0x0c] {
            var invalid = transformed
            invalid[start + 1] = digit // Reserved nibble or singular matrix.
            XCTAssertThrowsError(try program(sample(false, encoding: "/WinAnsiEncoding", custom: invalid)))
        }
        // The bundled CFF encodes its default Encoding offset as a long DICT integer.
        let operand = try XCTUnwrap(raw.prefix(100).range(of: Data([29, 0, 0, 0, 0, 16])))
        var custom = raw
        for i in 0..<4 { custom[operand.lowerBound + 1 + i] = UInt8(truncatingIfNeeded: raw.count >> (24 - i * 8)) }
        let tables: [[UInt8]] = [
            [1, 4, 1, 32, 66, 0, 65, 0, 67, 0],
            [0, 36] + Array(UInt8(1)...33) + [66, 65, 67],
            [128, 0, 3, 65, 0, 35, 66, 0, 34, 67, 0, 36],
            [129, 0, 3, 65, 0, 35, 66, 0, 34, 67, 0, 36]
        ]
        for table in tables {
            let coded = sample(false, encoding: "", custom: custom + Data(table))
            XCTAssertEqual(try program(coded).glyphs.map { $0.id.value }, [35, 34, 36])
            XCTAssertEqual(try PDFReadingSnapshot(data: coded).text(1).text, "BAC", "Encoding header \(table[0])")
            let image = try await PDFMetalDocument(data: coded).pageImage(page: 1, width: 320)
            let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
            XCTAssertGreaterThan(pixels.filter { $0 < 128 }.count, 200)
        }
        XCTAssertThrowsError(try program(sample(false, encoding: "", custom: custom + Data([1, 1, 254, 2]))))
        XCTAssertThrowsError(try program(sample(false, encoding: "<< /Differences [65 /UnknownGlyph] >>")))
        XCTAssertThrowsError(try program(sample(true, encoding: "<< /Differences [255 /B /C] >>")))
        XCTAssertEqual(SimpleGlyphNames.glyph("€"), "Euro")
        XCTAssertEqual(SimpleGlyphNames.text("caron"), "ˇ")
        XCTAssertEqual(SimpleGlyphNames.text("uni4E2D"), "中")
    }

    @MainActor func testWideCIDEncodingAndInheritedUnicodeRoundTrip() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func map(_ body: String, base: String = "") -> String {
            "<< \(base) /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        }
        func sample(_ codes: String, vertical: Bool = false) -> Data {
            fixture("BT /T 10 Tf 12 42 Td \(codes) ET", annotation: "/Resources << /Font << /T 10 0 R >> >>",
                    font: font, extraObjects: [
                """
                << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding 11 0 R /ToUnicode 12 0 R
                /DescendantFonts [<< /Subtype /CIDFontType2 /DW 600
                /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                /FontDescriptor << /FontFile2 7 0 R >> >>] >>
                """,
                map((vertical ? "/WMode 1 def " : "") + "1 begincidchar <FFFFFFFF> 41 endcidchar", base: "/UseCMap 13 0 R"),
                map("1 beginbfchar <FFFFFFFF> <D83DDE00> endbfchar", base: "/UseCMap 14 0 R"),
                map("""
                    4 begincodespacerange <41> <41> <8100> <81FF> <000000> <0000FF> <00010000> <00FFFFFF> endcodespacerange
                    1 begincodespacerange <F0000000> <FFFFFFFF> endcodespacerange
                    3 begincidchar <41> 36 <8141> 37 <000041> 38 endcidchar
                    1 begincidrange <0001FFFF> <00020000> 39 endcidrange
                    """),
                map("""
                    3 beginbfchar <41> <0041> <8141> <0042> <000041> <0043> endbfchar
                    1 beginbfrange <0001FFFF> <00020000> <0044> endbfrange
                    """)
            ])
        }
        let original = sample("[<418141000041> 50 <0001FFFFFFFFFFFF>] TJ")
        let page = try program(original)
        XCTAssertEqual(page.glyphs.map(\.code), [65, 0x8141, 65, 0x1ffff, 0xffffffff])
        XCTAssertEqual(page.glyphs.map { $0.id.value }, [36, 37, 38, 39, 41])
        let before = try await PDFReadingDocument(data: original).find("ABCD😀")
        XCTAssertEqual(before.count, 1)
        let editor = try PDFEditingDocument(data: original)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "😀ECBA")
        let saved = await editor.data
        let changed = try program(saved)
        XCTAssertEqual(changed.glyphs.map(\.code), [0xffffffff, 0x20000, 65, 0x8141, 65])
        XCTAssertEqual(changed.glyphs.map { $0.id.value }, [41, 40, 38, 37, 36])
        XCTAssertEqual(page.glyphs.map(\.transform), changed.glyphs.map(\.transform))
        let after = try await PDFReadingDocument(data: saved).find("😀ECBA")
        XCTAssertEqual(after.count, 1)
        _ = try await PDFMetalDocument(data: saved).render(page: 1, pixels: CGSize(width: 160, height: 120))
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("wide-cmap.pdf"))
        }
        let moving = try PDFEditingDocument(data: saved)
        let movable = try await moving.pageObjects(page: 1)
        try await moving.moveObjects([XCTUnwrap(movable.first)], by: CGSize(width: 5, height: 2))
        let moved = await moving.data
        let movedPage = try PDFReadingSnapshot(data: moved).text(1)
        XCTAssertEqual(movedPage.text, "😀ECBA")
        XCTAssertEqual(movedPage.clusters.count, 5)
        let reedit = try PDFEditingDocument(data: moved)
        let movedRuns = try await reedit.bodyRuns(page: 1)
        XCTAssertEqual(movedRuns.map(\.text), ["😀ECBA"])
        try await reedit.correct(XCTUnwrap(movedRuns.first), text: "ABCDE")
        let corrected = await reedit.data
        let correctedPage = try PDFReadingSnapshot(data: corrected).text(1)
        XCTAssertEqual(correctedPage.text, "ABCDE")
        XCTAssertEqual(correctedPage.clusters.flatMap(\.quads), movedPage.clusters.flatMap(\.quads))
        let correctedGlyphs = try program(corrected).glyphs
        XCTAssertEqual(correctedGlyphs.map { $0.id.value }, [36, 37, 38, 39, 40])
        for (old, new) in zip(changed.glyphs, correctedGlyphs) {
            XCTAssertEqual(new.transform.tx, old.transform.tx + 5, accuracy: 0.00001)
            XCTAssertEqual(new.transform.ty, old.transform.ty + 2, accuracy: 0.00001)
        }
        let movedReader = try PDFReadingDocument(data: corrected)
        let hits = try await movedReader.find("BCD")
        let middle = try XCTUnwrap(hits.first)
        let selected = try await movedReader.selection(from: middle.start, to: middle.end)
        XCTAssertEqual(selected.flatMap(\.quads), Array(correctedPage.clusters[1...3]).flatMap(\.quads))
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try corrected.write(to: URL(fileURLWithPath: dir).appendingPathComponent("wide-moved.pdf"))
        }
        let reopened = try PDFEditingDocument(data: saved)
        let second = try await reopened.bodyRuns(page: 1)
        XCTAssertEqual(second.map(\.text), ["😀ECBA"])
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).clusters.count, 5)
        try await reopened.replaceBodyText([(try XCTUnwrap(second.first), "C😀")])
        let shorter = await reopened.data
        XCTAssertEqual(try PDFReadingSnapshot(data: shorter).text(1).text, "C😀")
        let third = try await reopened.bodyRuns(page: 1)
        XCTAssertEqual(third.map(\.text), ["C😀"])
        try await reopened.correct(XCTUnwrap(third.first), text: "AB")
        let narrow = await reopened.data
        XCTAssertEqual(try PDFReadingSnapshot(data: narrow).text(1).text, "AB")
        // One-byte 41 conflicts with three-byte 000041 even though the
        // replacement itself contains only one- and two-byte codes.
        XCTAssertEqual(try program(narrow).spans.compactMap(\.actualText), [Data([254, 255, 0, 65, 0, 66])])
        let noConflict = try await reopened.bodyRuns(page: 1)
        try await reopened.correct(XCTUnwrap(noConflict.first), text: "BB")
        let unwrapped = await reopened.data
        XCTAssertFalse(try program(unwrapped).spans.contains { $0.actualText != nil })

        let quoted = try PDFEditingDocument(data: sample("10 TL <8141> Tj 1 .25 <000041> \" <FFFFFFFF> '"))
        let quoteRuns = try await quoted.bodyRuns(page: 1)
        XCTAssertEqual(quoteRuns.map(\.text), ["B", "C", "😀"])
        try await quoted.correct(XCTUnwrap(quoteRuns.first), text: "A")
        let lines = try await quoted.pageObjects(page: 1)
        XCTAssertEqual(lines.count, 3)
        try await quoted.moveObjects(Array(lines.suffix(2)), by: CGSize(width: 3, height: 1))
        let wrapped = try await quoted.bodyRuns(page: 1)
        XCTAssertEqual(wrapped.map(\.text), ["A", "C", "😀"])
        try await quoted.replaceBodyText([(wrapped[1], "E"), (wrapped[2], "D")])
        let unquoted = try await quoted.bodyRuns(page: 1)
        XCTAssertEqual(unquoted.map(\.text), ["A", "E", "D"])
        for (i, run) in unquoted.enumerated() {
            let expected = i == 0 ? quoteRuns[i].bounds : quoteRuns[i].bounds.offsetBy(dx: 3, dy: 1)
            XCTAssertEqual(run.bounds.minX, expected.minX, accuracy: 0.00001)
            XCTAssertEqual(run.bounds.minY, expected.minY, accuracy: 0.00001)
        }

        let column = try PDFEditingDocument(data: sample("<0000418141> Tj <8141> Tj", vertical: true))
        let verticalRuns = try await column.bodyRuns(page: 1)
        try await column.correct(XCTUnwrap(verticalRuns.first), text: "😀E")
        let prior = try await column.pageObjects(page: 1)
        XCTAssertEqual(prior.count, 2)
        for delta in [CGSize(width: 4, height: 1), CGSize(width: -2, height: -1)] {
            let objects = try await column.pageObjects(page: 1)
            try await column.moveObjects([XCTUnwrap(objects.first)], by: delta)
        }
        let verticalSave = await column.data
        let verticalEditor = try PDFEditingDocument(data: verticalSave)
        let verticalTargets = try await verticalEditor.bodyRuns(page: 1)
        XCTAssertEqual(verticalTargets.map(\.text), ["😀E", "B"])
        try await verticalEditor.replaceBodyText([(XCTUnwrap(verticalTargets.first), "C")])
        let verticalResult = try await verticalEditor.pageObjects(page: 1)
        XCTAssertEqual(try XCTUnwrap(verticalResult.first).bounds.minX, try XCTUnwrap(prior.first).bounds.minX + 2, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(verticalResult.last).bounds.minY, try XCTUnwrap(prior.last).bounds.minY, accuracy: 0.00001)

        let fragments = sample("<41> Tj <8141> Tj % adjacent\n[<000041> 25 <FFFFFFFF>] TJ")
        let fragmented = try PDFEditingDocument(data: fragments)
        let pieces = try await fragmented.bodyRuns(page: 1)
        XCTAssertEqual(pieces.map(\.text), ["A", "B", "C😀"])
        try await fragmented.correct(pieces[1], text: "E")
        let firstSave = await fragmented.data
        let firstPage = try PDFReadingSnapshot(data: firstSave).text(1)
        XCTAssertEqual(firstPage.text, "AEC😀")
        XCTAssertEqual(firstPage.clusters.count, 4)
        XCTAssertEqual(try program(firstSave).spans.compactMap(\.actualText).count, 3)
        let again = try PDFEditingDocument(data: firstSave)
        let next = try await again.bodyRuns(page: 1)
        XCTAssertEqual(next.map(\.text), ["A", "E", "C😀"])
        try await again.replaceBodyText([(next[1], "B"), (next[0], "D")])
        let secondSave = await again.data
        XCTAssertEqual(try program(secondSave).spans.compactMap(\.actualText).count, 2)
        let finalRuns = try await again.bodyRuns(page: 1)
        XCTAssertEqual(finalRuns.map(\.text), ["D", "B", "C😀"])
        let matches = try await PDFReadingDocument(data: secondSave).find("DBC😀")
        XCTAssertEqual(matches.count, 1)
        for (data, expected) in [(firstSave, "4100020000000041FFFFFFFF"), (secondSave, "0001FFFF8141000041FFFFFFFF")] {
            let actual = try program(data)
            let control = try program(sample("[<\(expected.dropLast(8))> 25 <FFFFFFFF>] TJ"))
            XCTAssertEqual(actual.glyphs.map(\.transform), control.glyphs.map(\.transform))
            XCTAssertEqual(actual.glyphs.map(\.id), control.glyphs.map(\.id))
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            for (name, data) in [("neighbors", firstSave), ("neighbors-again", secondSave), ("short", narrow)] {
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("wide-\(name).pdf"))
            }
        }
        for content in [
            "/Span << /ActualText <FEFF0043> >> BDC <000041> Tj EMC",
            "/Span << /SynomancerText 1 /ActualText <FEFF0041> >> BDC <000041> Tj EMC",
            "/Span << /SynomancerText 1 /ActualText <FEFF00430043> >> BDC <000041> Tj <000041> Tj EMC"
        ] {
            let protected = try PDFEditingDocument(data: sample(content))
            let protectedRuns = try await protected.bodyRuns(page: 1)
            XCTAssertTrue(protectedRuns.isEmpty)
            let originalText = try PDFReadingSnapshot(data: await protected.data).text(1).text
            let items = try await protected.pageObjects(page: 1)
            try await protected.moveObjects(items, by: CGSize(width: 1, height: 1))
            let kept = try await protected.bodyRuns(page: 1)
            XCTAssertTrue(kept.isEmpty)
            let movedData = await protected.data
            XCTAssertEqual(try PDFReadingSnapshot(data: movedData).text(1).text, originalText)
        }
        let sparse = try program(sample("<00004341000041> Tj"))
        XCTAssertEqual(sparse.glyphs.map(\.code), [0x43, 0x41, 0x41])
        XCTAssertEqual(sparse.glyphs.map { $0.id.value }, [0, 36, 38])
        for codes in ["<0000> Tj", "<FFFFFF> Tj", "<010043> Tj", "[<0001> <FFFF>] TJ"] {
            XCTAssertThrowsError(try program(sample(codes)))
        }
    }

    @MainActor func testMixedCIDEncodingAndOpenTypeRoundTrip() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let encoding = """
        begincmap /WMode 0 def
        2 begincodespacerange <00> <7F> <8100> <81FF> endcodespacerange
        1 begincidchar <41> 36 endcidchar
        1 begincidrange <8101> <8102> 37 endcidrange endcmap
        """
        let unicode = "3 beginbfchar <41> <0041> <8101> <0042> <8102> <0043> endbfchar"
        func sample(_ text: String) -> Data {
            fixture("BT /T 10 Tf 12 42 Td \(text) ET", annotation: "/Resources << /Font << /T 10 0 R >> >>",
                font: font, openType: true, extraObjects: [
                    """
                    << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding 11 0 R /ToUnicode 12 0 R
                    /DescendantFonts [<< /Subtype /CIDFontType2 /DW 1000 /W [36 [600 600 700]]
                    /FontDescriptor << /FontFile3 7 0 R >> >>] >>
                    """,
                    "<< /Length \(encoding.utf8.count) >>\nstream\n\(encoding)\nendstream",
                    "<< /Length \(unicode.utf8.count) >>\nstream\n\(unicode)\nendstream",
                ])
        }
        let data = sample("[<418101> 50 <810241>] TJ")
        let page = try program(data)
        XCTAssertEqual(page.glyphs.map(\.code), [65, 0x8101, 0x8102, 65])
        XCTAssertEqual(page.glyphs.map { $0.id.value }, [36, 37, 38, 36])
        XCTAssertEqual(page.glyphs.map { $0.transform.tx }, [4, 10, 15.5, 22.5])
        let reader = try PDFReadingDocument(data: data)
        let hits = try await reader.find("ABCA")
        XCTAssertEqual(hits.count, 1)
        let editor = try PDFEditingDocument(data: data)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "BACB")
        let changed = await editor.data
        let after = try program(changed)
        XCTAssertEqual(after.glyphs.map { $0.id.value }, [37, 36, 38, 37])
        XCTAssertEqual(after.glyphs.map(\.transform), page.glyphs.map(\.transform))
        let reopened = try PDFReadingDocument(data: changed)
        let updated = try await reopened.find("BACB")
        XCTAssertEqual(updated.count, 1)
        _ = try await PDFMetalDocument(data: changed).render(page: 1, pixels: CGSize(width: 160, height: 120))
        XCTAssertThrowsError(try program(sample("<4181> Tj")))
        XCTAssertThrowsError(try program(sample("<80> Tj")))
        let sparse = try program(sample("<428101> Tj"))
        XCTAssertEqual(sparse.glyphs.map { $0.id.value }, [0, 37])
        XCTAssertEqual(sparse.glyphs.map { $0.transform.tx }, [4, 14])
    }
    #endif

    func testIdentityToUnicodeSurrogateSlots() throws {
        let body = "1 beginbfrange <0000> <FFFF> <0000> endbfrange"
        let map = try UnicodeMap(Data(body.utf8), width: 2)
        XCTAssertEqual(map.values.count, 65536 - 2048)
        XCTAssertEqual(map.values[0xd7ff], "\u{d7ff}")
        XCTAssertNil(map.values[0xd800])
        XCTAssertNil(map.values[0xdfff])
        XCTAssertEqual(map.values[0xe000], "\u{e000}")
        let blocks = """
        2 beginbfrange <D800> <D8FF> <D800> <E000> <E0FF> <E000> endbfrange
        1 beginbfchar <D800> <D83DDE00> endbfchar
        """
        let embedded = try UnicodeMap(Data(blocks.utf8), width: 0)
        XCTAssertEqual(embedded.values[0xd800], "😀")
        XCTAssertEqual(embedded.values[0xe0ff], "\u{e0ff}")
        for bad in ["1 beginbfchar <D800> <D800> endbfchar",
                    "1 beginbfrange <0000> <00FF> <D800> endbfrange",
                    "1 beginbfrange <D800> <D800> [<D800>] endbfrange",
                    body + " 1 beginbfchar <0041> <0042> endbfchar"] {
            XCTAssertThrowsError(try UnicodeMap(Data(bad.utf8), width: 2))
        }
    }

    func testUnicodeRangesAndMalformedMappings() throws {
        let map = try UnicodeMap(Data("""
            1 beginbfchar <01> <00660069> endbfchar
            2 beginbfrange <02> <03> <4E00> <04> <05> [<D83DDE00> <00650301>] endbfrange
            """.utf8), width: 1)
        XCTAssertEqual(map.values, [1: "fi", 2: "一", 3: "丁", 4: "😀", 5: "é"])
        let padded = try UnicodeMap(Data("2 beginbfchar <41> <0041> <0020> <0020> endbfchar".utf8), width: 1)
        XCTAssertEqual(padded.values, [65: "A", 32: " "])
        for input in ["2 beginbfchar <20> <0020> <0020> <0042> endbfchar",
                      "1 beginbfchar <01> <00> endbfchar", "1 beginbfrange <01> <02> [<0041>] endbfrange",
                      "1 beginbfchar <0100> <0041> endbfchar", "1 beginbfchar <01> <0041>"] {
            XCTAssertThrowsError(try UnicodeMap(Data(input.utf8),width:1))
        }
    }

    @MainActor func testNonmarkingSeparation() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let none = "[/Separation /None /DeviceGray << /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [0] /N 1 >>]"
        let resources = """
            /Resources << /Font << /F 6 0 R >> /ColorSpace << /N \(none) >>
            /ExtGState << /Half << /ca .5 >> >> /XObject << /Ghost 10 0 R /Mask 11 0 R >> >>
            """
        func page(_ reference: Bool, _ letter: String) -> Data {
            let hidden = """
                q /N cs 16 0 0 10 20 32 cm /Ghost Do /Mask Do
                BI /W 1 /H 1 /BPC 8 /CS /N /F /AHx ID FF> EI
                BI /W 1 /H 1 /IM true /F /AHx ID 00> EI Q
                """
            return fixture("""
                0 1 0 rg 8 10 80 60 re f
                q \(reference ? "" : "/N cs 1 scn") 14 54 12 10 re W \(reference ? "n" : "f")
                1 0 0 rg 8 44 80 26 re f Q
                q \(reference ? "" : "/N cs") 0 0 1 RG 2 w 30 54 12 10 re \(reference ? "S" : "B") Q
                q \(reference ? "" : "/N CS") 1 0 0 rg 46 54 12 10 re \(reference ? "f" : "B") Q
                q \(reference ? "/Half gs" : "/N cs /Half gs 8 10 80 60 re f") 0 0 1 rg 62 54 12 10 re f Q
                \(reference ? "" : hidden)
                q \(reference ? "" : "/N cs") /Half gs 16 0 0 10 50 32 cm
                BI /W 1 /H 1 /BPC 8 /CS /RGB /F /AHx ID FF0000> EI Q
                BT /F 16 Tf 20 14 Td \(reference ? "3 Tr" : "/N cs") (A) Tj 0 Tr 0 0 1 rg (\(letter)) Tj ET
                q BT /F 16 Tf 55 14 Td \(reference ? "7 Tr" : "/N cs 4 Tr") (A) Tj ET
                1 0 0 rg 50 10 30 20 re f Q
                """, annotation: resources, font: font, extraObjects: ["""
                << /Type /XObject /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace \(none)
                /Filter /ASCIIHexDecode /Length 3 >>
                stream
                FF>
                endstream
                """, """
                << /Type /XObject /Subtype /Image /Width 1 /Height 1 /ImageMask true /Filter /ASCIIHexDecode /Length 3 >>
                stream
                00>
                endstream
                """])
        }
        let source = page(false, "B")
        XCTAssertEqual(try program(source).glyphs.map(\.visible), [false, true, false])
        let editor = try PDFEditingDocument(data: source)
        let images = try await editor.pageImages(page: 1)
        XCTAssertEqual(images.count, 1)
        let runs = try await editor.bodyRuns(page: 1)
        XCTAssertEqual(runs.first?.text, "B")
        try await editor.replaceBodyText([(XCTUnwrap(runs.first), "A")])
        let saved = await editor.data
        func erase(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 16, y: 56, width: 6, height: 6)]], style: .erase).data
        }
        let clean = try erase(saved)
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for (data, reference) in [(source, page(true, "B")), (saved, page(true, "A")), (clean, try erase(page(true, "A")))] {
            let actual = try await pixels(data)
            let expected = try await pixels(reference)
            XCTAssertEqual(actual, expected)
        }
        XCTAssertThrowsError(try program(fixture("/N cs 1 1 scn", annotation: "/Resources << /ColorSpace << /N \(none) >> >>")))
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("none-edited.pdf"))
            try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("none-clean.pdf"))
        }
    }

    @MainActor func testSeparationRoundTrip() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let blue = "[/Separation /InkBlue /DeviceRGB << /FunctionType 2 /Domain [0 1] /C0 [1 1 1] /C1 [0 0 1] /N 2 >>]"
        let red = "[/Separation /InkRed /DeviceRGB 11 0 R]"
        let calc = "{ dup mul }"
        let gray = "[/Separation /InkGray /DeviceGray 12 0 R]"
        let step = """
            [/Separation /InkStep /DeviceGray << /FunctionType 3 /Domain [0 1] /Bounds [.5]
            /Functions [<< /FunctionType 2 /Domain [0 1] /C0 [1] /C1 [1] /N 1 >>
                        << /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [0] /N 1 >>] /Encode [0 1 0 1] >>]
            """
        let source = fixture("""
            /B cs /R CS 1 SCN 4 w 16 54 16 10 re B
            .5 scn 36 54 12 10 re f q /K cs .5 sc 52 54 12 10 re f Q
            q /S cs .5 scn 68 54 12 10 re f Q
            q 64 0 0 10 16 39 cm /I Do Q
            q 32 0 0 8 48 27 cm BI /W 2 /H 1 /CS /B /BPC 16 /F /AHx ID 8000FFFF> EI Q
            1 sc BT /F 16 Tf 20 14 Td (AB) Tj ET
            """, annotation: """
            /Resources << /Font << /F 6 0 R >> /XObject << /I 10 0 R >>
            /ColorSpace << /B \(blue) /R \(red) /K \(gray) /S \(step) >> >>
            """, font: font, extraObjects: ["""
            << /Type /XObject /Subtype /Image /Width 4 /Height 1 /BitsPerComponent 2 /ColorSpace \(red)
            /Decode [1 0] /Mask [1 1] /Filter /ASCIIHexDecode /Length 3 >>
            stream
            1B>
            endstream
            """, """
            << /FunctionType 0 /Domain [0 1] /Range [0 1 0 1 0 1] /Size [2] /BitsPerSample 8
            /Filter /ASCIIHexDecode /Length 13 >>
            stream
            FFFFFFFF0000>
            endstream
            """, """
            << /FunctionType 4 /Domain [0 1] /Range [0 1] /Length \(calc.utf8.count) >>
            stream
            \(calc)
            endstream
            """])
        let editor = try PDFEditingDocument(data: source)
        let runs = try await editor.bodyRuns(page: 1)
        XCTAssertEqual(runs.map(\.text), ["AB"])
        try await editor.replaceBodyText([(XCTUnwrap(runs.first), "BA")])
        let saved = await editor.data
        let reader = try PDFReadingDocument(data: saved)
        let hits = try await reader.find("BA")
        XCTAssertEqual(hits.count, 1)
        let clean = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 20, y: 56, width: 8, height: 6)]], style: .erase).data
        for (version, data) in [source, saved, clean].enumerated() {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
            func check(_ x: Int, _ y: Int, _ rgb: [Int]) {
                let offset = (70 - y) * 4 * image.bytesPerRow + (x - 8) * 16
                for c in 0..<3 {
                    XCTAssertEqual(Int(pixels[offset + 2 - c]), rgb[c], accuracy: 2, "v\(version) \(x),\(y)")
                }
            }
            check(24, 59, version == 2 ? [255,255,255] : [0,0,255])
            check(16, 59, [255,0,0])
            check(42, 59, [191,191,255])
            check(58, 59, [64,64,64])
            check(74, 59, [0,0,0])
            check(24, 44, [255,0,0])
            check(40, 44, [255,255,255])
            check(56, 44, [255,170,170])
            check(56, 31, [191,191,255])
            check(72, 31, [0,0,255])
            let text = pixels[(45 * 4 * image.bytesPerRow)..<(58 * 4 * image.bytesPerRow)]
            XCTAssertGreaterThan(text.filter { $0 < 128 }.count, 100)
            XCTAssertTrue(stride(from: text.startIndex, to: text.endIndex, by: 4).allSatisfy { text[$0] == 255 })
        }
        for bad in ["/DeviceRGB << /FunctionType 2 /Domain [0 1] /N 1 >>",
                    "/DeviceGray << /FunctionType 2 /Domain [0 2] /N 1 >>", "/DeviceGray 1"] {
            XCTAssertThrowsError(try program(fixture("/P cs",
                annotation: "/Resources << /ColorSpace << /P [/Separation /Ink \(bad)] >> >>")))
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("spot-edited.pdf"))
            try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("spot-clean.pdf"))
        }
    }

    @MainActor func testPatternAppearanceFillAndStroke() async throws {
        let tile = "1 0 0 rg 0 0 8 8 re f"
        let body = """
            /Pattern cs /Hatch scn 0 0 1 RG 2 w
            q 1 0 0 1 2 0 cm 6 4 32 24 re 14 12 12 8 re B* Q
            /Fade scn 44 4 24 24 re f
            0 1 0 rg 8 32 16 4 re f
            """
        let source = fixture("", annotation: "/Annots [<< /Subtype /Square /F 28 /Rect [8 10 88 70] /AP << /N 10 0 R >> >>]",
            extraObjects: [
                """
                << /Subtype /Form /BBox [0 0 80 60] /Length \(body.utf8.count)
                /Resources << /Pattern << /Hatch 11 0 R /Fade << /PatternType 2
                /Shading << /ShadingType 2 /ColorSpace /DeviceRGB /Coords [48 0 64 0] /Extend [true true]
                /Function << /FunctionType 2 /Domain [0 1] /C0 [1 0 0] /C1 [0 0 1] /N 1 >> >> >> >> >> >>
                stream
                \(body)
                endstream
                """,
                """
                << /Type /Pattern /PatternType 1 /PaintType 1 /TilingType 1 /BBox [0 0 4 8]
                /XStep 8 /YStep 8 /Resources << >> /Length \(tile.utf8.count) >>
                stream
                \(tile)
                endstream
                """
            ])
        let image = try await PDFMetalDocument(data: source).pageImage(page: 1, width: 320)
        let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
        func check(_ x: Int, _ y: Int, _ rgb: [Int]) {
            let offset = ((60 - y) * 4 * 320 + x * 4) * 4
            for c in 0..<3 {
                XCTAssertEqual(Int(bytes[offset + 2 - c]), rgb[c], accuracy: 2, "at \(x),\(y)")
            }
        }
        check(9, 10, [255,0,0])
        check(13, 10, [255,255,255])
        check(25, 16, [255,255,255])
        check(8, 10, [0,0,255])
        check(45, 16, [255,0,0])
        check(66, 16, [0,0,255])
        check(70, 16, [255,255,255])
        check(14, 34, [0,255,0])
    }

    @MainActor func testLegacyWeaveWithMissingPatternResources() async throws {
        func sample(_ tag: String, resources: String = "") -> Data {
            let body = """
                0 1 0 rg 0 0 48 48 re f
                q 0 0 36 36 re W n /CS2 cs 1 0 0 /P1 scn 0 0 48 48 re f Q
                0 0 1 RG 2 w 0 0 48 48 re S
                """
            return fixture("", annotation: "/Annots [10 0 R]", extraObjects: [
                "<< /Subtype /Polygon /Rect [8 10 56 58] \(tag) /AP << /N 11 0 R >> >>",
                """
                << /Type /XObject /Subtype /Form /BBox [0 0 48 48] /Resources << \(resources) >> /Length \(body.utf8.count) >>
                stream
                \(body)
                endstream
                """
            ])
        }
        let tag = "/SynomancerHatch /weave /SynomancerHatchRotation 0"
        let input = sample(tag)
        let image = try await PDFMetalDocument(data: input).pageImage(page: 1, width: 800)
        let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
        func rgb(_ x: Int, _ y: Int) -> [UInt8] {
            let offset = (image.height - y - 1) * image.bytesPerRow + 4 * x
            return [pixels[offset + 2], pixels[offset + 1], pixels[offset]]
        }
        XCTAssertEqual(rgb(21, 35), [255, 0, 0])
        XCTAssertEqual(rgb(35, 35), [0, 255, 0])
        XCTAssertEqual(rgb(155, 21), [255, 0, 0])
        XCTAssertEqual(rgb(141, 155), [255, 0, 0])
        XCTAssertEqual(rgb(261, 35), [255, 0, 0])
        XCTAssertEqual(rgb(261, 395), [0, 255, 0])
        XCTAssertEqual(rgb(5, 35), [0, 0, 255])
        XCTAssertThrowsError(try program(sample("")))
        XCTAssertThrowsError(try program(sample(tag, resources: "/ColorSpace << /CS2 /DeviceRGB >>")))
    }

    @MainActor func testMissingStampBackgroundKeepsOtherMarksOnScreen() async throws {
        let body = "/Pattern cs /Missing scn 0 0 1 RG 2 w 4 4 32 32 re B 1 0 0 rg 12 12 8 8 re f"
        let data = fixture("0 1 0 rg 8 10 80 60 re f",
            annotation: "/Annots [<< /Subtype /Stamp /Rect [8 10 48 50] /AP << /N 10 0 R >> >>]",
            extraObjects: ["""
                << /Subtype /Form /BBox [0 0 40 40] /Resources << >> /Length \(body.utf8.count) >>
                stream
                \(body)
                endstream
                """])
        XCTAssertThrowsError(try program(data))
        let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
        let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
        func rgb(_ x: Int) -> [UInt8] {
            let i = ((60 - 16) * 4 * 320 + x * 4) * 4
            return [pixels[i + 2], pixels[i + 1], pixels[i]]
        }
        XCTAssertEqual(rgb(4), [0,0,255])
        XCTAssertEqual(rgb(8), [0,255,0])
        XCTAssertEqual(rgb(16), [255,0,0])
        let page = fixture(body)
        do {
            _ = try await PDFMetalDocument(data: page).pageImage(page: 1, width: 320)
            XCTFail("Missing page patterns must remain an error")
        } catch is PDFUnsupported {}
    }

    @MainActor func testIndexedPaintRoundTrip() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let profile = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData()) as Data
        let hex = profile.map { String(format: "%02X", $0) }.joined() + ">"
        let palette = "/P [/Indexed /DeviceRGB 2 <FF000000FF000000FF>]"
        let resources = """
            /Resources << /Font << /F 6 0 R >> /ExtGState << /Half << /ca .5 >> >>
            /ColorSpace << \(palette) /G [/Indexed [/CalGray << /WhitePoint [.95047 1 1.08883] >>] 1 10 0 R]
            /C [/Indexed [/ICCBased 11 0 R] 1 <000000FFFFFF>] >> >>
            """
        let source = fixture("""
            /P cs /P CS 2 SCN 4 w 16 54 16 10 re B
            1 sc q /G cs 1 scn 36 54 12 10 re f Q 52 54 12 10 re f
            q /Half gs 2 scn 68 54 12 10 re f Q
            q /C cs 16 38 16 10 re f 1 sc 36 38 12 10 re f Q
            2.8 scn 52 38 12 10 re f -1 sc 68 38 12 10 re f
            2 sc BT /F 16 Tf 24 16 Td (AB) Tj ET
            """, annotation: resources, font: font, extraObjects: [
                "<< /Filter /ASCIIHexDecode /Length 5 >>\nstream\n0080>\nendstream",
                "<< /N 3 /Range [.25 .75 .25 .75 .25 .75] /Filter /ASCIIHexDecode /Length \(hex.count) >>\nstream\n\(hex)\nendstream"
            ])
        let reader = try PDFReadingDocument(data: source)
        let hits = try await reader.find("AB")
        XCTAssertEqual(hits.count, 1)
        let editor = try PDFEditingDocument(data: source)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(XCTUnwrap(runs.first), "BA")])
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        let clean = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 20, y: 56, width: 8, height: 6)]], style: .erase).data
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            XCTAssertEqual(image.bytesPerRow, 1280)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for (version, data) in [source, saved, clean].enumerated() {
            let bytes = try await pixels(data)
            func check(_ x: Int, _ y: Int, _ rgb: [Int]) {
                let offset = ((70 - y) * 4 * 320 + (x - 8) * 4) * 4
                for c in 0..<3 {
                    XCTAssertEqual(Int(bytes[offset + 2 - c]), rgb[c], accuracy: 2, "v\(version) \(x),\(y)")
                }
            }
            check(24, 59, version == 2 ? [255,255,255] : [255,0,0])
            check(16, 59, [0,0,255])
            check(42, 59, [188,188,188])
            check(58, 59, [0,255,0])
            check(74, 59, [127,127,255])
            check(24, 43, [64,64,64])
            check(42, 43, [191,191,191])
            check(58, 43, [0,0,255])
            check(74, 43, [255,0,0])
            if version < 2 {
                let text = version == 0 ? "AB" : "BA"
                let reference = try await pixels(fixture("0 0 1 rg BT /F 16 Tf 24 16 Td (\(text)) Tj ET", font: font))
                let rows = (140 * 1280)..<(230 * 1280)
                XCTAssertEqual(bytes[rows], reference[rows])
                XCTAssertGreaterThan(bytes[rows].filter { $0 < 128 }.count, 100)
            }
        }
        for invalid in ["/Indexed /DeviceRGB 2 <000000>", "/Indexed /DeviceGray 256 <00>",
                        "/Indexed [/Indexed /DeviceGray 0 <00>] 0 <00>"] {
            XCTAssertThrowsError(try program(fixture("/P cs", annotation: "/Resources << /ColorSpace << /P [\(invalid)] >> >>")))
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("indexed-paint.pdf"))
            try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("indexed-paint-clean.pdf"))
        }
    }

    @MainActor func testProfiledImagePalettes() async throws {
        let gray = "[/CalGray << /WhitePoint [.95047 1 1.08883] >>]"
        let profile = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData()) as Data
        let hex = profile.map { String(format: "%02X", $0) }.joined() + ">"
        let source = fixture("""
            q 64 0 0 10 16 55 cm /I Do Q
            q 64 0 0 10 16 41 cm BI /W 2 /H 1 /CS [/I /Tone 1 <8040>] /BPC 1 /D [1 0] /F /AHx ID 40> EI Q
            q 64 0 0 10 16 27 cm BI /W 2 /H 1 /CS /Table /BPC 1 /F /AHx ID 40> EI Q
            q 64 0 0 10 16 13 cm BI /W 2 /H 1 /CS /Tone /BPC 16 /Intent /Perceptual /F /AHx ID 40008000> EI Q
            """, annotation: """
            /Resources << /XObject << /I 10 0 R >> /ColorSpace << /Tone \(gray)
            /Table [/Indexed [/ICCBased 11 0 R] 1 12 0 R] >> >>
            """, extraObjects: ["""
            << /Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 1 /Mask [0 0]
            /ColorSpace [/Indexed \(gray) 1 <8040>] /Decode [1 0] /Filter /ASCIIHexDecode /Length 3 >>
            stream
            40>
            endstream
            """, """
            << /N 3 /Range [.25 .75 .25 .75 .25 .75] /Filter /ASCIIHexDecode /Length \(hex.count) >>
            stream
            \(hex)
            endstream
            """, """
            << /Filter /ASCIIHexDecode /Length 13 >>
            stream
            000000FFFFFF>
            endstream
            """])
        let editor = try PDFEditingDocument(data: source)
        let images = try await editor.pageImages(page: 1)
        XCTAssertEqual(images.count, 4)
        let item = try XCTUnwrap(images.first { $0.bounds == CGRect(x: 8, y: 19, width: 64, height: 10) })
        try await editor.updatePageImage(item, offset: CGSize(width: 2, height: 0))
        let moved = await editor.data
        let reopened = try PDFEditingDocument(data: moved)
        let items = try await reopened.pageImages(page: 1)
        XCTAssertTrue(items.contains { $0.bounds == item.bounds.offsetBy(dx: 2, dy: 0) })
        let clean = try PDFRedactedCopy(source: moved, pageCount: 1,
            regions: [1: [CGRect(x: 25, y: 15, width: 10, height: 5)]], style: .erase).data
        for (version, data) in [source, moved, clean].enumerated() {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
            for (y, left, right) in [(60, 255, 188), (46, 137, 188), (32, 64, 191), (18, version == 2 ? 255 : 137, 188)] {
                for (x, expected) in [(32, left), (64, right)] {
                    let i = (70 - y) * 4 * image.bytesPerRow + (x - 8) * 16
                    for c in 0..<3 {
                        XCTAssertEqual(Int(pixels[i + c]), expected, accuracy: 2, "v\(version) \(x),\(y)")
                    }
                }
            }
        }
        XCTAssertThrowsError(try program(fixture("BI /W 2 /H 1 /CS [/I /Tone 1 <80>] /BPC 1 /F /AHx ID 40> EI",
            annotation: "/Resources << /ColorSpace << /Tone \(gray) >> >>")))
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("profile-palette.pdf"))
        }
    }

    @MainActor func testCalibratedColorSpaces() async throws {
        let white = "/WhitePoint [.95047 1 1.08883]"
        let matrix = "/Matrix [.4124564 .2126729 .0193339 .3575761 .7151522 .119192 .1804375 .072175 .9503041]"
        func sample(_ rgb: Bool) -> Data {
            let space = rgb ? "[/CalRGB << \(white) \(matrix) /Gamma [1 1 1] >>]"
                            : "[/CalGray << \(white) /BlackPoint [0 0 0] >>]"
            let half = rgb ? ".5 .5 .5" : ".5"
            let zero = rgb ? "0 0 0" : "0"
            let one = rgb ? "1 1 1" : "1"
            let stroke = rgb ? "1 0 0" : ".25"
            let bytes = rgb ? "808080>" : "80>"
            let mask = "/P cs \(half) scn 8 10 80 60 re f"
            return fixture("""
                q /P cs \(half) scn 16 54 32 12 re f /P CS \(stroke) SCN 6 w 52 60 m 78 60 l S Q
                q 16 40 64 12 re W n /Ramp sh Q
                q 64 0 0 12 16 26 cm /I Do Q
                q /M gs 16 12 64 12 re f Q
                """, annotation: """
                /Resources << /ColorSpace << /P \(space) >> /XObject << /I 10 0 R >>
                /ExtGState << /M << /SMask << /S /Luminosity /G 11 0 R /BC [\(zero)] >> >> >>
                /Shading << /Ramp << /ShadingType 2 /Coords [16 46 80 46] /ColorSpace \(space)
                /Function << /FunctionType 2 /Domain [0 1] /C0 [\(zero)] /C1 [\(one)] /N 1 >> >> >> >>
                """, extraObjects: ["""
                << /Type /XObject /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8
                /ColorSpace \(space) /Filter /ASCIIHexDecode /Length \(bytes.utf8.count) >>
                stream
                \(bytes)
                endstream
                """, """
                << /Type /XObject /Subtype /Form /BBox [8 10 88 70] /Length \(mask.utf8.count)
                /Resources << /ColorSpace << /P \(space) >> >> /Group << /S /Transparency /I true /CS \(space) >> >>
                stream
                \(mask)
                endstream
                """])
        }
        for rgb in [false, true] {
            let data = sample(rgb)
            let copy = try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 22, y: 56, width: 6, height: 8)]], style: .erase).data
            for (version, page) in [data, copy].enumerated() {
                let image = try await PDFMetalDocument(data: page).pageImage(page: 1, width: 320)
                let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
                let stroke = (70 - 60) * 4 * image.bytesPerRow + (64 - 8) * 16
                for (channel, value) in (rgb ? [0, 0, 255] : [137, 137, 137]).enumerated() {
                    XCTAssertEqual(Int(pixels[stroke + channel]), value, accuracy: 2)
                }
                for (x, y, expected) in [(25, 60, version == 0 ? 188 : 255), (38, 60, 188),
                                         (48, 46, 188), (48, 32, 188), (48, 18, 67)] {
                    let i = (70 - y) * 4 * image.bytesPerRow + (x - 8) * 16
                    for c in 0..<3 {
                        XCTAssertEqual(Int(pixels[i + c]), expected, accuracy: 2, "rgb \(rgb) v\(version) \(x),\(y)")
                    }
                }
            }
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let name = rgb ? "cal-rgb.pdf" : "cal-gray.pdf"
                try copy.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
        for bad in ["CalGray << >>", "CalGray << \(white) /Gamma 0 >>", "CalGray << /WhitePoint [1 0 1] >>",
                    "CalRGB << \(white) /Gamma [1 -1 1] >>", "CalRGB << \(white) /Matrix [1] >>"] {
            XCTAssertThrowsError(try program(fixture("/P cs", annotation: "/Resources << /ColorSpace << /P [/\(bad)] >> >>")))
        }
    }

    @MainActor func testICCComponentRanges() async throws {
        let profile = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData()) as Data
        let hex = profile.map { String(format: "%02X", $0) }.joined() + ">"
        func sample(_ commands: String, range: String = ".25 .75 .25 .75 .25 .75",
                    decode: String = "", jpeg: Data? = nil) -> Data {
            let bytes = jpeg.map { $0.map { String(format: "%02X", $0) }.joined() + ">" } ?? "000000404040>"
            let filter = jpeg == nil ? "/ASCIIHexDecode" : "[/ASCIIHexDecode /DCTDecode]"
            let resources = """
            /Resources << /ColorSpace << /P [/ICCBased 10 0 R] >> /XObject << /I 11 0 R >>
            /Shading << /A 12 0 R /M 13 0 R >> >>
            """
            let mesh = "0000000000FF00FFFFFF00FF000000FFFFFFFFFF>"
            return fixture(commands, annotation: resources, extraObjects: [
                "<< /N 3 /Range [\(range)] /Filter /ASCIIHexDecode /Length \(hex.count) >>\nstream\n\(hex)\nendstream",
                """
                << /Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 8
                /ColorSpace [/ICCBased 10 0 R] \(decode) /Filter \(filter) /Length \(bytes.count) >>
                stream
                \(bytes)
                endstream
                """,
                """
                << /ShadingType 2 /Coords [16 20 80 20] /ColorSpace /P
                /Function << /FunctionType 2 /Domain [0 1] /C0 [0 0 0] /C1 [1 1 1] /N 1 >> >>
                """,
                """
                << /ShadingType 5 /VerticesPerRow 2 /BitsPerCoordinate 8 /BitsPerComponent 8
                /ColorSpace [/ICCBased 10 0 R] /Decode [16 80 20 60 0 1 0 1 0 1]
                /Filter /ASCIIHexDecode /Length \(mesh.count) >>
                stream
                \(mesh)
                endstream
                """
            ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func red(_ data: Data, _ x: Int) -> Int { Int(data[(90 * 240 + (x - 8) * 3) * 4 + 2]) }
        let solid = try await pixels(sample("/P cs 0 0 0 scn 16 20 32 40 re f 1 1 1 sc 48 20 32 40 re f"))
        XCTAssertEqual(red(solid, 24), 64, accuracy: 2)
        XCTAssertEqual(red(solid, 72), 191, accuracy: 2)
        for op in ["/A sh", "/M sh"] {
            let image = try await pixels(sample(op))
            for (x, expected) in [(24,64), (40,96), (48,128), (56,159), (72,191)] {
                XCTAssertEqual(red(image, x), expected, accuracy: 2, "\(op) x=\(x)")
            }
        }
        let paint = "q 64 0 0 40 16 20 cm /I Do Q"
        let image = try await pixels(sample(paint))
        XCTAssertEqual(red(image, 24), 64, accuracy: 2)
        XCTAssertEqual(red(image, 72), 96, accuracy: 2)
        let reverse = try await pixels(sample(paint, decode: "/Decode [.75 .25 .75 .25 .75 .25]"))
        XCTAssertEqual(red(reverse, 24), 191, accuracy: 2)
        XCTAssertEqual(red(reverse, 72), 159, accuracy: 2)
        let explicit = try await pixels(sample(paint, decode: "/Decode [0 1 0 1 0 1]"))
        XCTAssertEqual(red(explicit, 72), 64, accuracy: 2)
        let jpeg = try await pixels(sample(paint, jpeg: Self.redJPEG))
        XCTAssertEqual(red(jpeg, 24), 191, accuracy: 2)
        let clean = try PDFRedactedCopy(source: sample("/M sh"), pageCount: 1,
            regions: [1: [CGRect(x: 40, y: 25, width: 12, height: 25)]], style: .erase).data
        let reopened = try await pixels(clean)
        XCTAssertEqual(red(reopened, 48), 255)
        XCTAssertEqual(red(reopened, 24), 64, accuracy: 2)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("icc-range-erased.pdf"))
        }
        for bad in ["0 1", ".8 .2 0 1 0 1", "0 1 0 1 0 2"] {
            XCTAssertThrowsError(try program(sample("/M sh", range: bad)))
        }
        XCTAssertThrowsError(try program(sample(paint, decode: "/Decode [0 1]")))
    }

    @MainActor func testRawICCScanDisplaysOnMetal() async throws {
        let output = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: output))
        var bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        let pdf = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let source = Data(Array(repeating: [UInt8(200), 40, 80], count: 64 * 64).flatMap { $0 })
        let provider = try XCTUnwrap(CGDataProvider(data: source as CFData))
        let image = try XCTUnwrap(CGImage(width: 64, height: 64, bitsPerComponent: 8, bitsPerPixel: 24,
            bytesPerRow: 192, space: space, bitmapInfo: [], provider: provider,
            decode: nil, shouldInterpolate: true, intent: .perceptual))
        pdf.beginPDFPage(nil)
        pdf.draw(image, in: bounds)
        pdf.endPDFPage()
        pdf.closePDF()
        let data = output as Data
        let doc = try PDFDocumentRef(data: data)
        let page = try XCTUnwrap(doc.page(at: 1))
        let engine = try PageProgram.interpret(.stored(page), PageGeometry(page), PageFontCache(), nil)
        XCTAssertEqual(engine.images.count, 1)
        XCTAssertFalse(engine.profiles.isEmpty)
        let tile = try await PDFMetalDocument(data: data).render(page: 1, pixels: bounds.size)
        var pixel = [UInt8](repeating: 0, count: 4)
        tile.texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(32, 32, 1, 1), mipmapLevel: 0)
        XCTAssertEqual(pixel, [80, 40, 200, 255])
    }

    @MainActor func testLegacyOCRBoundaryAndSplitTokens() async throws {
        let overlay = "Q\nq\nBT\n3 Tr\n/SynomancerOCR6 10 Tf 12 45 Td <0001> Tj ET Q"
        for prefix in ["", "\n"] {
            let data = fixture("q q Q", ocr: true, continuation: prefix + overlay)
            let page = try await PDFReadingDocument(data: data).text(1)
            XCTAssertEqual(page.text, "中")
            XCTAssertEqual(try program(data).glyphs.map(\.visible), [false])
        }
        let split = fixture("BT /F 10 Tf 3 Tr 12 45 Td <00", ocr: true, continuation: "01> Tj ET")
        let page = try await PDFReadingDocument(data: split).text(1)
        XCTAssertEqual(page.text, "中")
    }

    @MainActor func testNativeViewMapsRotatedPapersAndClampsShorterDocument() throws {
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 260, height: 240))
        view.scaleFactor = 2
        for angle in [0, 90, 180, 270] {
            let data = fixture("", rotation: angle, second: "", secondAnnotation: "/Rotate \(angle)")
            let document = try XCTUnwrap(PDFDocument(data: data))
            view.document = document
            let target = try XCTUnwrap(document.page(at: min(7, document.pageCount - 1)))
            view.go(to: target)
            let paper = view.convert(target.bounds(for: .cropBox), from: target)
            // Select 75% down the sheet in each view's coordinate system.
            #if os(macOS)
            let y = paper.maxY - paper.height * 0.75
            #else
            let y = paper.minY + paper.height * 0.75
            #endif
            let anchor = CGPoint(x: paper.minX + paper.width * 0.3, y: y)
            let user = view.convert(anchor, to: target)
            let geometry = try PDFReadingSnapshot(data: data).geometry(2)
            let local = user.applying(geometry.userToPage)
            XCTAssertEqual(local.x, geometry.size.width * 0.3, accuracy: 0.0001)
            XCTAssertEqual(local.y, geometry.size.height * 0.75, accuracy: 0.0001)
            XCTAssertTrue(view.currentPage === target)
        }
    }

    @MainActor func testReadingPointUsesVisiblePaperAndUnrotatedCropCoordinates() throws {
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 110, height: 100))
        for angle in [0, 90, 180, 270] {
            let document = try XCTUnwrap(PDFDocument(data: fixture("", rotation: angle)))
            let page = try XCTUnwrap(document.page(at: 0))
            view.document = document
            view.scaleFactor = 5
            let point = CGPoint(x: 59, y: 34)
            view.go(to: CGRect(origin: point, size: CGSize(width: 1, height: 1)), on: page)
            let visible = view.convert(page.bounds(for: .cropBox), from: page).intersection(view.bounds)
            let local = view.convert(point, from: page)
            XCTAssertTrue(visible.contains(local))
            let restored = view.convert(local, to: page)
            XCTAssertEqual(restored.x, point.x, accuracy: 1e-7)
            XCTAssertEqual(restored.y, point.y, accuracy: 1e-7)
        }
    }

    @MainActor func testCloseRequiresCurrentRevisionAndSuccessfulWrite() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        let original = fixture("")
        try original.write(to: file)
        let access = PDFViewerFileAccess(readEdition: { (original, original.count) }, write: { previous, data, _ in
            guard try Data(contentsOf: file) == previous else { throw PDFUnsupported("changed on disk") }
            try data.write(to: file, options: .atomic)
        })
        let model = ViewerModel()
        await model.open(file, initial: 1, access: access)
        let first = try XCTUnwrap(model.current?.id)
        XCTAssertTrue(model.canClose(revision: first, discarding: false))
        model.note = (1, .zero)
        XCTAssertFalse(model.canClose(revision: first, discarding: true))
        model.note = nil
        model.edit([.init(page: 1, action: .note(at: CGPoint(x: 24, y: 24), text: "draft", color: .red))])
        XCTAssertFalse(model.canClose(revision: first, discarding: true))
        for _ in 0..<500 where model.operation { try await Task.sleep(for: .milliseconds(10)) }
        let second = try XCTUnwrap(model.current?.id)
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(model.canClose(revision: second, discarding: false))
        XCTAssertTrue(model.canClose(revision: second, discarding: true))
        let stale = await model.saveForClose(revision: first)
        XCTAssertFalse(stale)
        XCTAssertEqual(try Data(contentsOf: file), original)
        let other = fixture("q Q")
        try other.write(to: file)
        let failed = await model.saveForClose(revision: second)
        XCTAssertFalse(failed)
        XCTAssertTrue(model.dirty)
        XCTAssertEqual(try Data(contentsOf: file), other)
        try original.write(to: file)
        let saved = await model.saveForClose(revision: second)
        XCTAssertTrue(saved)
        XCTAssertFalse(model.dirty)
        let reopened = try await PDFReadingDocument(data: Data(contentsOf: file)).annotations(1)
        XCTAssertEqual(reopened.first?.contents, "draft")
    }

    @MainActor func testLibraryUpdateRequiresSaveAndRefreshesWriter() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        let original = fixture("")
        try original.write(to: file)
        let access = PDFViewerFileAccess(snapshot: {
            let data = try Data(contentsOf: file)
            return .init(data: data, prefix: original.count, diskLength: data.count, synchronize: { saved in
                guard try Data(contentsOf: file) == saved else { throw PDFUnsupported("not saved") }
                return 1
            }, write: { previous, edited, _ in
                guard previous == data else { throw PDFUnsupported("stale writer") }
                try edited.write(to: file, options: .atomic)
            })
        })
        let model = ViewerModel()
        await model.open(file, initial: 1, access: access)
        XCTAssertFalse(model.canUpdateLibrary)
        for label in ["One", "Two"] {
            model.edit([.init(page: 1, action: .note(at: CGPoint(x: 30, y: 30), text: label, color: .yellow))])
            for _ in 0..<500 where model.operation { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.canUpdateLibrary)
            await model.save()
            XCTAssertTrue(model.canUpdateLibrary)
            await model.updateLibrary(access)
            XCTAssertNil(model.error)
            XCTAssertEqual(model.libraryChanges, 1)
        }
        let marks = try await PDFReadingDocument(data: Data(contentsOf: file)).annotations(1)
        XCTAssertEqual(marks.map(\.contents), ["One", "Two"])
    }

    @MainActor func testLibrarySnapshotUsesDiskBaselineAndPinnedWriter() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        let original = fixture("")
        try original.write(to: file)
        let editor = try PDFEditingDocument(data: original)
        try await editor.apply([.init(page: 1, action: .note(at: CGPoint(x: 24, y: 24), text: "Book", color: .red))],
                               expected: editor.revision)
        let display = await editor.data
        let access = PDFViewerFileAccess(snapshot: {
            .init(data: display, prefix: original.count, diskLength: original.count) { previous, edited, count in
                guard count == 1, try Data(contentsOf: file) == previous else { throw PDFUnsupported("wrong baseline") }
                try edited.write(to: file, options: .atomic)
            }
        })
        let model = ViewerModel()
        await model.open(file, initial: 1, access: access)
        XCTAssertEqual(model.current?.copy.data, display)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertTrue(model.canWrite)
        XCTAssertFalse(model.dirty)
        await model.save()
        XCTAssertNil(model.error)
        XCTAssertEqual(try Data(contentsOf: file), display)
        model.edit([.init(page: 1, action: .comment(index: 0, text: "Updated"))])
        for _ in 0..<500 where model.operation { try await Task.sleep(for: .milliseconds(10)) }
        await model.save()
        XCTAssertNil(model.error)
        let items = try await PDFReadingDocument(data: Data(contentsOf: file)).annotations(1)
        XCTAssertEqual(items.map(\.contents), ["Updated"])
        let restricted = ViewerModel()
        await restricted.open(file, initial: 1, access: .init(snapshot: {
            .init(data: display, prefix: original.count, diskLength: original.count, warning: "Copy only", write: nil)
        }))
        XCTAssertEqual(restricted.error, "Copy only")
        restricted.edit([.init(page: 1, action: .remove(index: 0))])
        for _ in 0..<500 where restricted.operation { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(restricted.dirty)
        XCTAssertFalse(restricted.canWrite)
    }

    @MainActor func testBatchPageEditsOnSampleBooks() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let source = env["PDF_PRINT_SAMPLES"], let output = env["PDF_PRINT_OUTPUT"] else {
            throw XCTSkip("Provide sample books and a disposable PDF output directory")
        }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: source),
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "pdf" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let original = try Data(contentsOf: file)
            let count = try PDFReadingSnapshot(data: original).count
            guard count >= 4 else { continue }
            let editor = try PDFEditingDocument(data: original)
            let selection: Set<Int> = [2, count - 1]
            let survivors = (1...count).filter { !selection.contains($0) }
            try await editor.organize(.move(to: 1), pages: selection, expected: editor.revision)
            let moved = await editor.data
            XCTAssertEqual(try PDFEditingDocument.sourcePageOrder(in: moved, editionLength: original.count),
                           (selection.sorted() + survivors).map(Optional.some))
            try await editor.organize(.rotateCounterclockwise, pages: [1, 2], expected: editor.revision)
            let rotated = await editor.data
            let before = try XCTUnwrap(PDFDocument(data: original))
            let after = try XCTUnwrap(PDFDocument(data: rotated))
            for (i, number) in selection.sorted().enumerated() {
                let angle = try XCTUnwrap(before.page(at: number - 1)).rotation
                XCTAssertEqual(after.page(at: i)?.rotation, (angle + 270) % 360)
            }
            try await editor.organize(.delete, pages: [1, 2], expected: editor.revision)
            let target = URL(fileURLWithPath: output).appendingPathComponent("batch-" + file.lastPathComponent)
            try await editor.save(to: target, expected: editor.revision)
            let reopened = try Data(contentsOf: target)
            XCTAssertEqual(try PDFEditingDocument.sourcePageOrder(in: reopened, editionLength: original.count),
                           survivors.map(Optional.some))
            XCTAssertEqual(try Data(contentsOf: file), original)
            print("Verified batch page edits", file.lastPathComponent, count)
        }
    }

    @MainActor func testBatchPageOrganizerAndSave() async throws {
        let original = fixture("", second: "", catalog: "/PageLabels << /Nums [0 << /S /r >>] >>")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try original.write(to: url)
        let access = PDFViewerFileAccess(readEdition: {
            (try Data(contentsOf: url), original.count)
        }, write: { _, bytes, _ in try bytes.write(to: url, options: .atomic) })
        let model = ViewerModel()
        await model.open(url, initial: 1, access: access)
        func wait(_ order: [Int?]) async throws {
            for _ in 0..<500 where model.operation { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(model.operation)
            XCTAssertNil(model.error)
            XCTAssertEqual(model.current?.sourcePages, order)
        }
        let first = try XCTUnwrap(model.current)
        model.organize(.insertBlank)
        try await wait([1, nil, 2])
        model.organize(.insertBlank)
        try await wait([1, nil, nil, 2])
        model.organize(.delete, pages: [1, 4], revision: first.id)
        XCTAssertFalse(model.operation)
        let before = try XCTUnwrap(model.current)
        model.organize(.move(to: 2), pages: [1, 4], revision: before.id)
        try await wait([nil, 1, 2, nil])
        XCTAssertEqual(model.displayPage, 2)
        XCTAssertEqual(model.current?.numbering.labels[1], "i")
        XCTAssertEqual(model.current?.numbering.labels[2], "ii")
        model.change { editor, _ in await editor.undo() }
        try await wait([1, nil, nil, 2])
        XCTAssertEqual(model.current?.copy.data, before.copy.data)
        model.change { editor, _ in await editor.redo() }
        try await wait([nil, 1, 2, nil])
        model.organize(.rotateClockwise, pages: [2, 3], revision: try XCTUnwrap(model.current).id)
        try await wait([nil, 1, 2, nil])
        let rotated = try XCTUnwrap(model.current)
        let pages = try XCTUnwrap(PDFDocument(data: rotated.copy.data))
        XCTAssertEqual((0..<4).map { pages.page(at: $0)?.rotation }, [0, 90, 90, 0])
        model.organize(.delete, pages: [1, 4], revision: rotated.id)
        try await wait([1, 2])
        XCTAssertEqual(model.displayPage, 1)
        await model.save()
        XCTAssertNil(model.error)
        let reopened = try await ViewerRevision.open(url, access: access)
        XCTAssertEqual(reopened.sourcePages, [1, 2])
        XCTAssertEqual(reopened.numbering.labels, ["i", "ii"])
        let saved = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(saved.page(at: 0)?.rotation, 90)
        XCTAssertEqual(saved.page(at: 1)?.rotation, 90)
    }

    @MainActor func testInvalidPageBatchesLeaveRevisionUntouched() async throws {
        let bytes = fixture("", second: "")
        let editor = try PDFEditingDocument(data: bytes)
        let id = await editor.revision
        let invalid: [(PDFPageBatchOperation, Set<Int>, UUID)] = [
            (.move(to: 2), [1, 2], id), (.move(to: 0), [1], id), (.delete, [1, 2], id),
            (.delete, [], id), (.delete, [3], id), (.rotateClockwise, [0], id),
            (.rotateCounterclockwise, [1, 2], UUID())
        ]
        for (action, pages, expected) in invalid {
            do {
                try await editor.organize(action, pages: pages, expected: expected)
                XCTFail("Accepted invalid page batch")
            } catch is PDFUnsupported {}
        }
        try await editor.organize(.move(to: 1), pages: [1, 2], expected: id)
        let after = await editor.revision
        let data = await editor.data
        let undo = await editor.canUndo
        XCTAssertEqual(after, id)
        XCTAssertEqual(data, bytes)
        XCTAssertFalse(undo)
    }

    @MainActor func testLibraryPageOriginsAcrossEditingAndReopening() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = fixture("", second: "")
        try original.write(to: url)
        let access = PDFViewerFileAccess(readEdition: {
            let data = try Data(contentsOf: url)
            return (data, data.starts(with: original) ? original.count : nil)
        }, write: { _, edited, _ in try edited.write(to: url, options: .atomic) })
        let model = ViewerModel()
        await model.open(url, initial: 1, access: access)
        func verify(_ pages: [Int?]) async throws {
            for _ in 0..<500 where model.operation { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(model.error)
            XCTAssertEqual(model.current?.sourceCount, 2)
            XCTAssertEqual(model.current?.sourcePages, pages)
        }
        try await verify([1, 2])
        model.organize(.moveLater)
        try await verify([2, 1])
        model.organize(.duplicate)
        try await verify([2, 1, nil])
        model.organize(.insertBlank)
        try await verify([2, 1, nil, nil])
        model.change { editor, _ in await editor.undo() }
        try await verify([2, 1, nil])
        model.change { editor, _ in await editor.redo() }
        try await verify([2, 1, nil, nil])
        await model.save()
        let opened = ViewerModel()
        await opened.open(url, initial: 1, access: access)
        XCTAssertEqual(opened.displayPage, 2)
        XCTAssertEqual(opened.current?.sourcePage(1), 2)
        XCTAssertNil(opened.current?.sourcePage(3))
        XCTAssertNil(opened.current?.sourcePage(4))
        opened.organize(.delete)
        for _ in 0..<500 where opened.operation { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(opened.error)
        XCTAssertNil(opened.current?.physicalPage(1))
        XCTAssertEqual(opened.current?.physicalPage(2), 1)
        try fixture("q Q", second: "").write(to: url, options: .atomic)
        let foreign = try await ViewerRevision.open(url, access: access)
        XCTAssertNil(foreign.sourcePage(1))
        XCTAssertNil(foreign.physicalPage(1))
    }

    @MainActor func testRecognizeCurrentPageAndSave() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = fixture("", second: "")
        try original.write(to: url)
        let access = PDFViewerFileAccess {
            try Data(contentsOf: url)
        } write: { previous, edited, count in
            guard previous == original, count == 2 else { throw PDFUnsupported("save baseline") }
            try edited.write(to: url, options: .atomic)
        }
        let model = ViewerModel()
        await model.open(url, initial: 2, access: access)
        model.recognizePage { input in
            guard input.page == 2, input.words.isEmpty else { throw PDFUnsupported("OCR target") }
            return [PDFOCRLine(text: "Scan", start: CGPoint(x: 12, y: 40), end: CGPoint(x: 60, y: 40), height: 12)]
        }
        for _ in 0..<500 where model.operation { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertTrue(model.canWrite && model.dirty)
        XCTAssertEqual(try Data(contentsOf: url), original)
        await model.save()
        XCTAssertNil(model.error)
        XCTAssertFalse(model.dirty)
        let reopened = try PDFReadingDocument(data: Data(contentsOf: url))
        let first = try await reopened.words(1)
        let second = try await reopened.words(2)
        XCTAssertTrue(first.isEmpty)
        XCTAssertEqual(second.first?.text, "Scan")
    }

    func testNativePreviewRendersForcedDraftAboveReplacementBody() throws {
        PDFMetalDocument.installPageDrawing()
        let source = try XCTUnwrap(PDFCore.PDFDocument(data: fixture("1 0 0 rg 8 10 80 60 re f", rotation: 90)))
        let changed = try XCTUnwrap(PDFCore.PDFDocument(data: fixture("0 0 1 rg 8 10 80 60 re f", rotation: 90)))
        let page = try XCTUnwrap(source.page(at: 0)), body = try XCTUnwrap(changed.page(at: 0))
        let draft = PDFAnnotation(bounds: CGRect(x: 25, y: 25, width: 40, height: 30), forType: .square, withProperties: nil)
        let snapshot = PDFSnapshotAnnotation(page: 1, name: "draft", bounds: draft.bounds, contents: "",
            author: "Test", modified: nil, opacity: 1, action: .square(draft.bounds, width: 3, color: .red))
        draft.appearance = try snapshot.standaloneAppearance()
        page.addAnnotation(draft)
        draft.shouldDisplay = false
        let rect = Rect2D(x: -10, y: -20, width: 120, height: 160)
        func raster(_ foreground: [PDFAnnotation]) throws -> RasterPixels {
            var canvas = try RasterCanvas(width: 100, height: 120)
            let preview = page.rasterPreview(for: .cropBox, body: body, foreground: { foreground })
            try preview.draw(into: &canvas, frame: rect)
            return try canvas.pixels()
        }
        let background = try raster([])
        let foreground = try raster([draft])
        XCTAssertEqual(Array(background.bytes.prefix(4)), [0, 0, 255, 255])
        XCTAssertNotEqual(background.bytes, foreground.bytes)
        XCTAssertFalse(draft.shouldDisplay)
        XCTAssertTrue(draft.page === page)
    }

    func testCroppedOCRBitmapKeepsRotationAndPixelPhase() throws {
        PDFMetalDocument.installPageDrawing()
        for angle in [0, 90, 180, 270] {
            let source = try PDFDocumentRef(data: fixture("0 g 8 10 80 60 re f", rotation: angle))
            let page = try XCTUnwrap(source.page(at: 1))
            let target = Rect2D(x: 18.25, y: 25.4, width: 21.7, height: 12.5)
            let crop = try PDFPageRaster.ScanRegion(page, region: target, maximumSide: 164)
            let input = try crop.render(page, number: 1)
            let projected = crop.bounds.applying(crop.userToBitmap)
            let restored = projected.applying(input.toPage)
            XCTAssertEqual(restored.minX, target.minX, accuracy: 0.0001)
            XCTAssertEqual(restored.minY, target.minY, accuracy: 0.0001)
            XCTAssertEqual(restored.width, target.width, accuracy: 0.0001)
            XCTAssertEqual(restored.height, target.height, accuracy: 0.0001)
            XCTAssertEqual(input.pixels.width, Int(crop.pixelBounds.width))
            XCTAssertEqual(input.pixels.height, Int(crop.pixelBounds.height))
            let middle = input.pixels.height / 2 * input.pixels.bytesPerRow + input.pixels.width / 2 * 4
            XCTAssertEqual(Array(input.pixels.bytes[middle..<middle + 4]), [0, 0, 0, 255])
        }
    }

    @MainActor func testOCRRevisionAndRendering() async throws {
        let original = fixture("BT /F 8 Tf 12 54 Td (AB) Tj ET", rotation: 90, baseFont: "Helvetica")
        let editor = try PDFEditingDocument(data: original)
        let box = CGRect(x: 8, y: 10, width: 30, height: 24)
        try await editor.apply([.init(page: 1, action: .square(box, width: 2, color: .red))],
                               expected: editor.revision)
        let before = try await ViewerRevision.load(editor)
        let marked = try await before.image(1, width: 240)
        let input = try await before.ocrInput(page: 1)
        let displayed = try await before.image(1, width: 240)
        func pixels(_ image: CGImage) throws -> Data {
            try XCTUnwrap(image.dataProvider?.data) as Data
        }
        XCTAssertNotEqual(try PDFPlatformImage.pixels(marked).bytes, try input.pixels.onWhite().bytes)
        XCTAssertEqual(try pixels(marked), try pixels(displayed))
        XCTAssertEqual(input.words.first?.text, "AB")
        let start = try Geometry64.apply(input.toPage, to: Point2D(x: 48, y: 160))
        let end = try Geometry64.apply(input.toPage, to: Point2D(x: 144, y: 160))
        XCTAssertEqual(start.x, 48, accuracy: 0.001)
        XCTAssertEqual(start.y, 22, accuracy: 0.001)
        let line = PDFOCRLine(text: "中😀", start: start, end: end, height: 10)
        try await editor.addOCR([line], page: 1, expected: before.id)
        let after = try await ViewerRevision.load(editor)
        let rendered = try await after.image(1, width: 240)
        XCTAssertEqual(try pixels(marked), try pixels(rendered))
        let matches = try await after.reader.find("中😀")
        let match = try XCTUnwrap(matches.first)
        let selection = try await after.reader.selection(from: match.start, to: match.end)
        XCTAssertEqual(selection.first?.text, line.text)
        XCTAssertEqual(selection.first?.quads.filter { !$0.visible }.count, 2)
        do {
            try await editor.addOCR([line], page: 1, expected: before.id)
            XCTFail("accepted stale result")
        } catch is PDFUnsupported {}
        let invalid = PDFOCRLine(text: "invalid", start: start, end: start, height: 1)
        XCTAssertThrowsError(try PDFOCRTextLayer.write(into: original, pages: [1: [line, invalid]]))
        await editor.undo()
        let undone = await editor.data
        XCTAssertEqual(undone, before.copy.data)
        await editor.redo()
        let redone = await editor.data
        XCTAssertEqual(redone, after.copy.data)
    }

    @MainActor func testUnembeddedInvisibleCIDLayer() async throws {
        let content = "BT /F 10 Tf 3 Tr 12 45 Td <00010002> Tj ET"
        let data = fixture(content, ocr: true)
        let reader = try PDFReadingDocument(data: data)
        let matches = try await reader.find("中😀")
        let match = try XCTUnwrap(matches.first)
        let fragments = try await reader.selection(from: match.start, to: match.end)
        XCTAssertEqual(fragments.first?.text, "中😀")
        let quads = try XCTUnwrap(fragments.first?.quads)
        XCTAssertEqual(quads.count, 2)
        XCTAssertTrue(quads.allSatisfy { !$0.visible })
        XCTAssertEqual(quads.last?.topLeft.x, 14)
        let parsed = try program(data)
        XCTAssertEqual(parsed.glyphs.map(\.visible), [false, false])
        XCTAssertTrue(parsed.commands.isEmpty)
        _ = try await PDFMetalDocument(data: data).render(page: 1, pixels: CGSize(width: 80, height: 60))
        let visible = content.replacingOccurrences(of: "3 Tr", with: "0 Tr")
        XCTAssertThrowsError(try program(fixture(visible, ocr: true)))
    }

    @MainActor func testInvisibleTrueTypeWithoutOutlines() async throws {
        let map = "2 beginbfchar <41> <4E2D> <42> <6587> endbfchar"
        func sample(_ mode: Int, _ file: String, mapping: Bool = true) -> Data {
            fixture("12 18 5 6 re f BT /T 10 Tf \(mode) Tr 16 45 Td (AB) Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: Data([1, 0]), extraObjects: [
                    """
                    << /Type /Font /Subtype /TrueType /BaseFont /Scan /FirstChar 65 /LastChar 66 /Widths [650 500]
                    \(mapping ? "/ToUnicode 11 0 R" : "")
                    /FontDescriptor << /Ascent 800 /Descent -200 \(file) >> >>
                    """,
                    "<< /Length \(map.utf8.count) >>\nstream\n\(map)\nendstream"
                ])
        }
        let reference = try await PDFMetalDocument(data: fixture("12 18 5 6 re f")).pageImage(page: 1, width: 160)
        for file in ["", "/FontFile2 7 0 R"] {
            let data = sample(3, file)
            let glyphs = try program(data).glyphs
            XCTAssertEqual(glyphs.map(\.visible), [false, false])
            XCTAssertEqual(glyphs[1].transform.tx - glyphs[0].transform.tx, 6.5, accuracy: 0.001)
            XCTAssertEqual(try PDFReadingSnapshot(data: data).text(1).text, "中文")
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 160)
            XCTAssertEqual(try XCTUnwrap(image.dataProvider?.data) as Data, try XCTUnwrap(reference.dataProvider?.data) as Data)
            let doc = try XCTUnwrap(PDFDocument(data: data))
            doc.page(at: 0)?.addAnnotation(PDFAnnotation(bounds: CGRect(x: 35, y: 20, width: 10, height: 10),
                                                        forType: .square, withProperties: nil))
            let saved = try doc.serialized()
            let hits = try await PDFReadingDocument(data: saved).find("中文")
            XCTAssertEqual(hits.count, 1)
            for mode in [0, 1, 4, 7] { XCTAssertThrowsError(try program(sample(mode, file))) }
            XCTAssertThrowsError(try program(sample(3, file, mapping: false)))
        }
    }

    @MainActor func testCIDTextWithoutUsableOutlinesSurvivesAnnotationSave() async throws {
        let map = "2 beginbfchar <0001> <4E2D> <0002> <D83DDE00> endbfchar"
        func sample(_ subtype: String, file: String, mode: Int, vertical: Bool = false,
                    widths: String = "[1 [600 1000]]", unicode: String = "/ToUnicode 11 0 R") -> Data {
            fixture("0 g 10 12 5 5 re f BT /T 10 Tf \(mode) Tr 12 45 Td <00010002> Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: Data([1, 0]), openType: true,
                extraObjects: [
                    """
                    << /Type /Font /Subtype /Type0 /BaseFont /Scan /Encoding /Identity-\(vertical ? "V" : "H")
                    \(unicode) /DescendantFonts [<< /Type /Font /Subtype /\(subtype) /BaseFont /Scan
                    /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>
                    /W \(widths) /DW2 [880 -1100] /FontDescriptor << /Ascent 800 /Descent -200 \(file) >> >>] >>
                    """,
                    "<< /Length \(map.utf8.count) >>\nstream\n\(map)\nendstream"
                ])
        }
        let pixels = CGSize(width: 80, height: 60)
        let reference = try await PDFMetalDocument(data: fixture("0 g 10 12 5 5 re f"))
            .pageImage(page: 1, width: 80, size: pixels, annotations: .screen)
        for (subtype, file) in [("CIDFontType0", ""), ("CIDFontType0", "/FontFile3 7 0 R"),
                                ("CIDFontType2", "/FontFile2 7 0 R")] {
            let data = sample(subtype, file: file, mode: 3)
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 80, size: pixels, annotations: .screen)
            XCTAssertEqual(try XCTUnwrap(image.dataProvider?.data) as Data,
                           try XCTUnwrap(reference.dataProvider?.data) as Data)
            let doc = try XCTUnwrap(PDFDocument(data: data))
            let page = try XCTUnwrap(doc.page(at: 0))
            page.addAnnotation(PDFAnnotation(bounds: CGRect(x: 40, y: 20, width: 8, height: 8),
                                             forType: .square, withProperties: nil))
            let saved = try doc.serialized()
            XCTAssertEqual(PDFDocument(data: saved)?.page(at: 0)?.annotations.count, 1)
            let reader = try PDFReadingDocument(data: saved)
            let matches = try await reader.find("中😀")
            let match = try XCTUnwrap(matches.first)
            let fragments = try await reader.selection(from: match.start, to: match.end)
            let quads = try XCTUnwrap(fragments.first?.quads)
            XCTAssertEqual(quads.map(\.visible), [false, false])
            XCTAssertEqual(quads.last?.topLeft.x, 10)
            let vertical = try program(sample(subtype, file: file, mode: 3, vertical: true))
            XCTAssertEqual(vertical.glyphs.count, 2)
            XCTAssertEqual(vertical.glyphs.last!.transform.ty - vertical.glyphs.first!.transform.ty, 11, accuracy: 0.001)
            for mode in [0, 7] {
                XCTAssertThrowsError(try program(sample(subtype, file: file, mode: mode)))
            }
            XCTAssertThrowsError(try program(sample(subtype, file: file, mode: 3, widths: "[1]")))
            XCTAssertThrowsError(try program(sample(subtype, file: file, mode: 3, unicode: "")))
        }
    }

    private func type3Sample(_ text: String, rotation: Int = 0,
                             first: String = "6 0 0 0 5 7 d1 0 0 1 7 re f 4 0 1 7 re f",
                             second: String = "6 0 d0 0 0 1 rg 0 0 5 7 re f",
                             matrix: String = ".1 0 0 .1 0 0", box: String = "0 -2 6 7",
                             nested: Bool = false, masked: Bool = false) -> Data {
        func body(_ content: String, fields: String = "") -> String {
            "<< \(fields) /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
        }
        let inner = nested ? "/Font << /T 10 0 R /Inner << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >>" : ""
        let ink = "1 0 0 rg BT /T 20 Tf 16 30 Td \(text) ET 66 30 4 14 re f"
        let ext = masked ? "/ExtGState << /M << /SMask << /S /Alpha /G 17 0 R >> >> >>" : ""
        return fixture(masked ? "q /M gs 8 10 80 60 re f Q" : ink,
            rotation: rotation, annotation: "/Resources << /Font << /T 10 0 R >> \(ext) >>", extraObjects: [
                """
                << /Type /Font /Subtype /Type3 /Name /T /FontBBox [\(box)] /FontMatrix [\(matrix)]
                /Encoding << /Type /Encoding /Differences [65 /A /B /C /D] >>
                /CharProcs << /A 11 0 R /B 12 0 R /C 13 0 R /D 14 0 R >>
                /FirstChar 65 /LastChar 68 /Widths [6 6 6 6] /ToUnicode 15 0 R
                /Resources << \(inner) /XObject << /Dot 16 0 R >> /ExtGState << /Reset << /TR2 /Default >> >> >> >>
                """,
                body(first), body(second),
                body("6 0 0 0 5 7 d1 5 0 0 7 0 0 cm /Dot Do"),
                body("6 0 0 0 5 7 d1 5 0 0 7 0 0 cm BI /W 3 /H 2 /IM true /D [1 0] ID EI EI"),
                body("4 beginbfchar <41> <0041> <42> <0042> <43> <0043> <44> <0044> endbfchar"),
                body("45 49>", fields: "/Type /XObject /Subtype /Image /Width 3 /Height 2 /ImageMask true /Decode [1 0] /Filter /ASCIIHexDecode")
            ] + (masked ? [body(ink, fields: """
                /Type /XObject /Subtype /Form /BBox [8 10 88 70] /Resources << /Font << /T 10 0 R >> >>
                /Group << /S /Transparency /I true /CS /DeviceRGB >>
                """)] : []))
    }

    @MainActor func testType3MaskWholeGlyphRedaction() async throws {
        let source = type3Sample("(AB) Tj", masked: true)
        let parsed = try program(source)
        XCTAssertTrue(parsed.procedureRanges.isEmpty)
        XCTAssertEqual(parsed.masks.first?.procedureRanges.count, 2)
        let cut = CGRect(x: 16.5, y: 36, width: 0.5, height: 1)
        let clean = try PDFRedactedCopy(source: source, pageCount: 1, regions: [1: [cut]], style: .erase).data
        let result = try program(clean)
        XCTAssertTrue(result.masks.isEmpty && result.glyphs.isEmpty && result.resources.images.isEmpty)
        for data in [source, clean] {
            let page = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 160)
            let pixels = try XCTUnwrap(page.dataProvider?.data) as Data
            func value(_ x: Int) -> UInt8 { pixels[((70 - 36) * 320 + (x - 8) * 2) * 4] }
            XCTAssertEqual(value(25), data == source ? 0 : 255)
            XCTAssertEqual(value(31), 0)
            XCTAssertEqual(value(68), 0)
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mask-type3.pdf"))
        }
    }

    @MainActor func testType3UnknownBounds() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let source = type3Sample("(AB) Tj", first: "6 0 1 1 4 5 d1 1 1 3 4 re f",
                                 second: "6 0 0 0 5 7 d1 0 0 5 7 re f", matrix: ".1 0 0 .1 .5 .2", box: "0 0 0 0")
        let page = try PDFReadingSnapshot(data: source).text(1)
        XCTAssertEqual(page.text, "AB")
        let a = try XCTUnwrap(page.clusters.first?.quads.first)
        XCTAssertEqual(a.topLeft, CGPoint(x: 20, y: 26))
        XCTAssertEqual(a.bottomRight, CGPoint(x: 26, y: 34))
        XCTAssertNotNil(page.position(at: CGPoint(x: 22, y: 30), tolerance: 0))
        XCTAssertNil(page.position(at: CGPoint(x: 10, y: 30), tolerance: 0))
        let mixed = type3Sample("(ABA) Tj", box: "0 0 0 0")
        XCTAssertEqual(try PDFReadingSnapshot(data: mixed).text(1).text, "ABA")

        let editor = try PDFEditingDocument(data: source)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "BA")
        let saved = await editor.data
        let edited = try PDFReadingSnapshot(data: saved).text(1)
        XCTAssertEqual(edited.text, "BA")
        let b = try XCTUnwrap(edited.clusters.first?.quads.first)
        XCTAssertEqual(b.topLeft, CGPoint(x: 18, y: 22))
        XCTAssertEqual(b.bottomRight, CGPoint(x: 28, y: 36))
        let actual = try await pixels(saved)
        let expected = try await pixels(fixture("1 0 0 rg 26 34 10 14 re f 40 36 6 8 re f 66 30 4 14 re f"))
        XCTAssertEqual(actual, expected)
        let reopened = try PDFEditingDocument(data: saved)
        let revised = try await reopened.bodyRuns(page: 1)
        try await reopened.replaceBodyText([(XCTUnwrap(revised.first), "AB")])
        let restored = await reopened.data
        XCTAssertEqual(try PDFReadingSnapshot(data: restored).text(1).clusters.flatMap(\.quads), page.clusters.flatMap(\.quads))
        let erased = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 29, y: 37, width: 1, height: 1)]], style: .erase).data
        let clean = try await pixels(erased)
        let control = try await pixels(fixture("1 0 0 rg 40 36 6 8 re f 66 30 4 14 re f"))
        XCTAssertEqual(clean, control)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("type3-unknown.pdf"))
            try erased.write(to: URL(fileURLWithPath: dir).appendingPathComponent("type3-unknown-erased.pdf"))
        }
    }

    @MainActor func testType3FontMatrix() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let matrix = ".08 .06 -.06 .08 .5 0"
        for angle in [0, 90, 180, 270] {
            let source = type3Sample("[(A) 30 (B)] TJ", rotation: angle, matrix: matrix)
            // The matrix projects the six-unit advance to 9.6 points.
            // TJ subtracts 0.6, with no vertical displacement.
            let reference = fixture("""
                1 0 0 rg q 1.6 1.2 -1.2 1.6 26 30 cm 0 0 1 7 re f 4 0 1 7 re f Q
                q 0 0 1 rg 1.6 1.2 -1.2 1.6 35 30 cm 0 0 5 7 re f Q 66 30 4 14 re f
                """, rotation: angle)
            let actual = try await pixels(source)
            let expected = try await pixels(reference)
            XCTAssertEqual(actual, expected)
            let page = try PDFReadingSnapshot(data: source).text(1)
            XCTAssertEqual(page.text, "AB")
            if angle == 0 {
                let a = try XCTUnwrap(page.clusters.first?.quads.first)
                XCTAssertEqual(a.topLeft.x, 9.6, accuracy: 1e-5)
                XCTAssertEqual(a.topLeft.y, 28.8, accuracy: 1e-5)
                XCTAssertEqual(a.topRight.x, 19.2, accuracy: 1e-5)
                XCTAssertEqual(a.topRight.y, 21.6, accuracy: 1e-5)
                XCTAssertNotNil(page.position(at: CGPoint(x: 10, y: 29), tolerance: 0))
            }
        }
        let quarter = "0 .1 -.1 0 1 0"
        let rotated = type3Sample("(A) Tj", matrix: quarter)
        let actual = try await pixels(rotated)
        let expected = try await pixels(fixture("1 0 0 rg 22 30 14 2 re f 22 38 14 2 re f 66 30 4 14 re f"))
        XCTAssertEqual(actual, expected)
        let quad = try XCTUnwrap(PDFReadingSnapshot(data: rotated).text(1).clusters.first?.quads.first)
        XCTAssertEqual(quad.topLeft.x, quad.topRight.x, accuracy: 1e-5)
        XCTAssertEqual(quad.topLeft.y - quad.topRight.y, 12, accuracy: 1e-5)
        XCTAssertThrowsError(try program(type3Sample("(A) Tj", first: "7 0 d0", matrix: quarter)))
        XCTAssertThrowsError(try program(type3Sample("(A) Tj", matrix: "0 .1 0 .1 0 0")))
        // The two pages initially share font resources. Rebinding page one
        // must leave page two's procedures, selection and matrix untouched.
        let original = type3Sample("(AB) Tj", matrix: matrix)
        let originalQuads = try PDFReadingSnapshot(data: original).text(1).clusters.flatMap(\.quads)
        let pair = try PDFEditingDocument(data: original)
        try await pair.organize(.duplicate, page: 1, expected: pair.revision)
        for replacement in ["BA", "AB"] {
            let targets = try await pair.bodyRuns(page: 1)
            try await pair.correct(XCTUnwrap(targets.first), text: replacement)
            let data = await pair.data
            let snapshot = try PDFReadingSnapshot(data: data)
            let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: data as CFData)!))
            for n in 1...2 {
                let page = try snapshot.text(n)
                XCTAssertEqual(page.text, n == 1 ? replacement : "AB")
                XCTAssertEqual(page.clusters.flatMap(\.quads), originalQuads)
                let resources = try XCTUnwrap(dict(XCTUnwrap(doc.page(at: n)?.dictionary), "Resources"))
                let font = try XCTUnwrap(dict(XCTUnwrap(dict(resources, "Font")), "T"))
                let values = try numbers(list(font, "FontMatrix"), 6)
                XCTAssertEqual(values[4], n == 1 ? 0 : 0.5)
                let procs = try XCTUnwrap(dict(font, "CharProcs"))
                let a = try decoded(XCTUnwrap(stream(procs, "A")))
                XCTAssertEqual(String(decoding: a, as: UTF8.self).components(separatedBy: " cm").count, n == 1 ? 2 : 1)
            }
            let rendered = try await pixels(data)
            let reference = try await pixels(type3Sample("(\(replacement)) Tj", matrix: matrix))
            XCTAssertEqual(rendered, reference)
        }
        let mirrored = "-.1 0 0 .1 2 0"
        func shorten(_ source: Data) async throws -> Data {
            let editor = try PDFEditingDocument(data: source)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.replaceBodyText([(XCTUnwrap(runs.first), "A")])
            return await editor.data
        }
        let saved = try await shorten(type3Sample("(AB) Tj (B) Tj", matrix: mirrored))
        let shifted = try await shorten(type3Sample("40 0 Td (AB) Tj (B) Tj", matrix: "-.1 0 0 .1 0 0"))
        let glyphs = try program(saved).glyphs
        XCTAssertEqual(glyphs.map(\.code), [65, 66])
        XCTAssertEqual(try XCTUnwrap(glyphs.last).transform.tx - XCTUnwrap(glyphs.first).transform.tx, -24, accuracy: 1e-5)
        let reflected = try await pixels(saved)
        let control = try await pixels(fixture("""
            1 0 0 rg 54 30 2 14 re f 46 30 2 14 re f 66 30 4 14 re f
            0 0 1 rg 22 30 10 14 re f
            """))
        XCTAssertEqual(reflected, control)
        let shiftedPixels = try await pixels(shifted)
        XCTAssertEqual(shiftedPixels, control)
        let erased = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 54, y: 35, width: 1, height: 1)]], style: .erase).data
        let clean = try await pixels(erased)
        let remaining = try await pixels(fixture("1 0 0 rg 66 30 4 14 re f 0 0 1 rg 22 30 10 14 re f"))
        XCTAssertEqual(clean, remaining)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try shifted.write(to: URL(fileURLWithPath: dir).appendingPathComponent("type3-mirror-td.pdf"))
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("type3-mirror.pdf"))
            try erased.write(to: URL(fileURLWithPath: dir).appendingPathComponent("type3-mirror-erased.pdf"))
        }
    }

    @MainActor func testType3TextGeometryMetalAndEditing() async throws {
        for angle in [0, 90, 180, 270] {
            let source = type3Sample("[(A) 50 (B)] TJ", rotation: angle)
            let control = fixture("1 0 0 rg 16 30 2 14 re f 24 30 2 14 re f q 0 0 1 rg 27 30 10 14 re f Q 66 30 4 14 re f",
                                  rotation: angle)
            let scene = try program(source)
            XCTAssertEqual(scene.glyphs.map(\.code), [65, 66])
            XCTAssertEqual(scene.procedureRanges.count, 2)
            let t = scene.glyphs.map(\.transform)
            XCTAssertEqual(hypot(t[0].tx - t[1].tx, t[0].ty - t[1].ty), 11, accuracy: 0.0001)
            let reader = try PDFReadingDocument(data: source)
            let hits = try await reader.find("AB")
            XCTAssertEqual(hits.count, 1)
            let actual = try await PDFMetalDocument(data: source).pageImage(page: 1, width: 320)
            let expected = try await PDFMetalDocument(data: control).pageImage(page: 1, width: 320)
            XCTAssertEqual(try XCTUnwrap(actual.dataProvider?.data) as Data,
                           try XCTUnwrap(expected.dataProvider?.data) as Data)
        }
        let repeated = try program(type3Sample("(CCDD) Tj 0 1 0 rg (CD) Tj"))
        XCTAssertEqual(repeated.resources.images.count, 2)
        XCTAssertEqual(repeated.procedureRanges.count, 6)
        let editor = try PDFEditingDocument(data: type3Sample("(ABCD) Tj"))
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "DCBA")
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "DCBA")
        let scene = try program(saved)
        XCTAssertEqual(scene.glyphs.map(\.code), [68, 67, 66, 65])
        XCTAssertEqual(scene.resources.images.count, 1)
        let mask = try XCTUnwrap(scene.resources.images.values.first)
        XCTAssertEqual(mask.bytes, [0,0,0,0, 255,0,0,255, 0,0,0,0, 0,0,0,0, 255,0,0,255, 0,0,0,0])
        _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 320)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("type3-edited.pdf"))
        }
        let updated = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(try XCTUnwrap(updated.first), "CAB")])
        let shorter = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: shorter).text(1).text, "CAB")
    }

    @MainActor func testType3NestedTextDrawsWithoutLeakingIntoSearch() async throws {
        let leaf = """
            6 0 0 0 5 7 d1 /Span << /ActualText (hidden) /MCID 9 >> BDC
            BT /Inner 5 Tf (X) Tj ET EMC 4 0 1 7 re f
            """
        let parent = "6 0 d0 /Artifact BMC BT /T 10 Tf (A) Tj ET EMC"
        for angle in [0, 90, 180, 270] {
            let data = type3Sample("/Span << /MCID 3 >> BDC (BA) Tj EMC", rotation: angle,
                                   first: leaf, second: parent, nested: true)
            let control = fixture("""
                1 0 0 rg BT /F 10 Tf 16 30 Td (X) Tj ET 24 30 2 14 re f
                BT /F 10 Tf 28 30 Td (X) Tj ET 36 30 2 14 re f 66 30 4 14 re f
                """, rotation: angle, baseFont: "Helvetica")
            let scene = try program(data)
            XCTAssertEqual(scene.glyphs.map(\.code), [66, 65])
            XCTAssertEqual(scene.spans.map(\.mcid), [3])
            XCTAssertEqual(scene.spans.first?.glyphRange, 0..<2)
            XCTAssertEqual(scene.procedureRanges.count, 2)
            let actual = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            let expected = try await PDFMetalDocument(data: control).pageImage(page: 1, width: 320)
            XCTAssertEqual(try XCTUnwrap(actual.dataProvider?.data) as Data,
                           try XCTUnwrap(expected.dataProvider?.data) as Data)
            let reader = try PDFReadingDocument(data: data)
            let words = try await reader.text(1)
            XCTAssertEqual(words.text, "BA")
            XCTAssertEqual(words.clusters.count, 2)
            let hits = try await reader.find("BA")
            let hit = try XCTUnwrap(hits.first)
            let selection = try await reader.selection(from: hit.end, to: hit.start)
            XCTAssertEqual(selection.map(\.text).joined(), "BA")
            XCTAssertEqual(selection.flatMap(\.quads).count, 2)
            let internalHits = try await reader.find("X")
            XCTAssertTrue(internalHits.isEmpty)
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            XCTAssertEqual(runs.map(\.text), ["BA"])
            try await editor.correct(XCTUnwrap(runs.first), text: "AB")
            let saved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "AB")
            XCTAssertEqual(try program(saved).glyphs.map(\.code), [65, 66])
            if angle == 0, let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("type3-nested.pdf"))
            }
        }
    }

    func testType3NestedTextRedactionAndRecursion() throws {
        let leaf = "6 0 0 0 5 7 d1 BT /Inner 5 Tf (X) Tj ET 4 0 1 7 re f"
        let parent = "6 0 d0 BT /T 10 Tf (A) Tj ET"
        let other = "6 0 d0 BT /T 10 Tf (B) Tj ET"
        for (a, b) in [(parent, leaf), (other, parent)] {
            XCTAssertThrowsError(try program(type3Sample("(A) Tj", first: a, second: b, nested: true))) {
                XCTAssertTrue(String(describing: $0).contains("cyclic Type 3 procedure"))
            }
        }
        let inside = String(repeating: "X", count: 250)
        let outside = String(repeating: "A", count: 200)
        let bulk = "6 0 d0 BT /Inner 1 Tf 3 Tr (\(inside)) Tj ET"
        XCTAssertThrowsError(try program(type3Sample("(\(outside)) Tj", first: bulk, nested: true))) {
            XCTAssertTrue(String(describing: $0).contains("glyph budget"))
        }
        let colored = "6 0 d0 0 1 0 rg 0 0 1 7 re f"
        let stencil = "6 0 0 0 5 7 d1 BT /T 10 Tf (B) Tj ET"
        XCTAssertThrowsError(try program(type3Sample("(A) Tj", first: stencil, second: colored, nested: true)))
        for angle in [0, 90, 180, 270] {
            for x in [17, 24] {
                func redact(_ text: String) throws -> PageProgram {
                    let source = type3Sample(text, rotation: angle, first: leaf, second: parent, nested: true)
                    let result = try PDFRedactedCopy(source: source, pageCount: 1,
                        regions: [1: [CGRect(x: x, y: 32, width: 1, height: 2)]], style: .blackout, resolution: .native)
                    return try program(result.data)
                }
                let removed = try redact("(BA) Tj")
                let reference = try redact("[-600 (A)] TJ")
                XCTAssertTrue(removed.glyphs.isEmpty)
                let paths = [removed, reference].map { page in
                    page.commands.map { command in
                        if case .path(let elements, _) = command { return elements }
                        return []
                    }.filter { !$0.isEmpty }
                }
                XCTAssertEqual(paths[0], paths[1])
            }
        }
    }

    func testType3FontRetainsProceduresAfterCacheRelease() throws {
        let font = try autoreleasepool { () throws -> PageFont in
            let data = type3Sample("(AB) Tj")
            let doc = try PDFDocumentRef(data: data)
            let page = try XCTUnwrap(doc.page(at: 1))
            let resources = try XCTUnwrap(dict(ResourceDict.stored(page.dictionary), "Resources"))
            let fonts = try XCTUnwrap(dict(resources, "Font"))
            return try PageFontCache().load(XCTUnwrap(dict(fonts, "T")), page: .stored(page))
        }
        XCTAssertTrue(font.canReplace(66))
        let glyph = try Type3Font.Body(font.procedure(66))
        XCTAssertEqual(glyph.width, 6)
        XCTAssertFalse(glyph.stencil)
    }

    private static let redJPEG = Data(base64Encoded:
        "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/2wBDAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAARCAABAAIDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAn/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAAAAAACQr/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCL4Ap1/D//2Q==")

    func testJPEG2000EmbeddedColorSpace() throws {
        // Lossless 2 x 1 red/green RGB image encoded with OpenJPEG.
        let image = try XCTUnwrap(Data(base64Encoded: "AAAADGpQICANCocKAAAAFGZ0eXBqcDIgAAAAAGpwMiAAAAAtanAyaAAAABZpaGRyAAAAAQAAAAIAAwcHAAAAAAAPY29scgEAAAAAABAAAACWanAyY/9P/1EALwAAAAAAAgAAAAEAAAAAAAAAAAAAAAIAAAABAAAAAAAAAAAAAwcBAQcBAQcBAf9SAAwAAAABAQAEBAAB/1wABEBA/2QAJQABQ3JlYXRlZCBieSBPcGVuSlBFRyB2ZXJzaW9uIDIuNS40/5AACgAAAAAAHgAB/5PPtAwHg3/fgBAMBd+AEABX/9k="))
        func sample(_ fields: String, width: Int = 2, codestream: Data? = nil) throws -> [UInt8] {
            let image = codestream ?? image
            let token = String(repeating: "x", count: image.count)
            let object = """
            << /Type /XObject /Subtype /Image /Width \(width) /Height 1 /Filter /JPXDecode
               \(fields) /Length \(image.count) >>
            stream
            \(token)
            endstream
            """
            var data = fixture("20 0 0 12 16 22 cm /Fm Do", extraObjects: [object])
            data.replaceSubrange(try XCTUnwrap(data.range(of: Data("/Fm 5 0 R /Im".utf8))), with: Data("/Fm 10 0 R/Im".utf8))
            data.replaceSubrange(try XCTUnwrap(data.range(of: Data(token.utf8))), with: image)
            let ref = try XCTUnwrap(PDFDocumentRef(data: data).page(at: 1))
            let page = try PageProgram(page: ref, geometry: PageGeometry(ref))
            let legacy = try program(data)
            XCTAssertEqual(page.resources.images.values.first?.bytes, legacy.resources.images.values.first?.bytes)
            return try XCTUnwrap(page.resources.images.values.first).bytes
        }
        let expected: [UInt8] = [255, 0, 0, 255, 0, 255, 0, 255]
        XCTAssertEqual(try sample(""), expected)
        XCTAssertEqual(try sample("/BitsPerComponent 8 /ColorSpace /DeviceRGB"), expected)
        XCTAssertThrowsError(try sample("", width: 3))
        XCTAssertThrowsError(try sample("/SMaskInData 1"))
        XCTAssertThrowsError(try sample("/ColorSpace /DeviceGray"))
        XCTAssertEqual(try sample("/ColorSpace /DeviceRGB /Decode [1 0 1 0 1 0]"), expected)
        let marker = try XCTUnwrap(image.range(of: Data([0xff, 0x4f, 0xff, 0x51])))
        let stream = Data(image[marker.lowerBound...])
        XCTAssertEqual(try sample("/ColorSpace /DeviceRGB", codestream: stream), expected)
    }

    @MainActor func testInlineJPEGAndCMYK() async throws {
        // Constant red JFIF and Adobe CMYK cyan. Place an apparent end marker
        // and EI inside a length-delimited comment before the actual scan.
        var red = try XCTUnwrap(Self.redJPEG)
        red.insert(contentsOf: [255,254,0,8,255,217,32,69,73,32], at: 2)
        let cyan = try XCTUnwrap(Data(base64Encoded:
            "/9j/7gAOQWRvYmUAZAAAAAAC/9sAQwABAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB/9sAQwEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB/8AAFAgAAQACBAERAAIRAQMRAQQRAP/EABUAAQEAAAAAAAAAAAAAAAAAAAkK/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/EABUBAQEAAAAAAAAAAAAAAAAAAAkK/8QAFBEBAAAAAAAAAAAAAAAAAAAAAP/aAA4EAQACEQMRBAAAPwAXxTr+F/D/2Q=="))
        func sample(_ jpeg: Data, _ fields: String = "/CS /RGB /F /DCT", hex: Bool = false) throws -> Data {
            let token = hex ? jpeg.map { String(format: "%02X", $0) }.joined() + ">" : String(repeating: "x", count: jpeg.count)
            let body = "q 20 0 0 12 16 22 cm BI /W 2 /H 1 /BPC 8 \(fields) ID \(token) EI Q"
            var file = fixture(body + " BT /G 12 Tf 20 52 Td (ABC) Tj ET", baseFont: "Helvetica")
            if !hex {
                let range = try XCTUnwrap(file.range(of: Data(token.utf8)))
                file.replaceSubrange(range, with: jpeg)
            }
            return file
        }
        func bytes(_ file: Data) throws -> [UInt8] {
            let scene = try program(file)
            return try XCTUnwrap(scene.resources.images.values.first).bytes
        }
        let gray = try XCTUnwrap(Data(base64Encoded:
            "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wgALCAABAAIBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAA//aAAgBAQAAAAE//8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABBQJ//8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQAGPwJ//8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPyF//9oACAEBAAAAEH//xAAUEAEAAAAAAAAAAAAAAAAAAAAA/9oACAEBAAE/EH//2Q=="))
        XCTAssertEqual(try bytes(sample(gray, "/CS /G /F /DCT")), [127,127,127,255, 127,127,127,255])
        func softMask(_ jpeg: Data, decode: String = "[0 1]") throws -> Data {
            let token = String(repeating: "x", count: jpeg.count)
            let mask = """
                << /Type /XObject /Subtype /Image /Width 2 /Height 1 /ColorSpace /DeviceGray
                /BitsPerComponent 8 /Filter /DCTDecode /Decode \(decode) /Length \(jpeg.count) >>
                stream
                \(token)
                endstream
                """
            var file = fixture("20 0 0 12 16 22 cm /Im Do", mask: "/SMask 10 0 R", extraObjects: [mask])
            file.replaceSubrange(try XCTUnwrap(file.range(of: Data(token.utf8))), with: jpeg)
            return file
        }
        XCTAssertEqual(try bytes(softMask(gray))[3], 127)
        XCTAssertEqual(try bytes(softMask(gray, decode: "[1 0]"))[3], 128)
        XCTAssertThrowsError(try bytes(softMask(red)))
        let original = try sample(red)
        let rgb = try bytes(original)
        XCTAssertGreaterThan(rgb[0], 250)
        XCTAssertLessThan(rgb[1], 4)
        XCTAssertLessThan(rgb[2], 4)
        XCTAssertEqual(rgb[3], 255)
        func rgbObject(_ fields: String) throws -> [UInt8] {
            let token = String(repeating: "x", count: red.count)
            var file = fixture("/Test Do", annotation: "/Resources << /XObject << /Test 10 0 R >> >>",
                extraObjects: ["""
                    << /Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 8
                    /ColorSpace /DeviceRGB /Filter /DCTDecode \(fields) /Length \(red.count) >>
                    stream
                    \(token)
                    endstream
                    """])
            file.replaceSubrange(try XCTUnwrap(file.range(of: Data(token.utf8))), with: red)
            return try bytes(file)
        }
        XCTAssertEqual(try rgbObject(""), rgb)
        XCTAssertEqual(try rgbObject("/Decode [1 0 1 0 1 0]"),
                       rgb.enumerated().map { $0.offset % 4 == 3 ? 255 : 255 - $0.element })
        XCTAssertThrowsError(try rgbObject("/DecodeParms << /ColorTransform 2 >>"))
        let chain = "/CS /RGB /F [/AHx /DCTDecode] /DP [null << /ColorTransform 1 >>]"
        XCTAssertEqual(try bytes(sample(red, chain, hex: true)), rgb)
        for bad in [try sample(red.dropLast(2)), try sample(red, "/CS /G /F /DCT"),
                    try sample(red, "/CS /RGB /F /DCT /DP << /ColorTransform 2 >>"),
                    try sample(red + Data([42]), chain, hex: true)] {
            XCTAssertThrowsError(try program(bad))
        }
        let fields = "/CS /CMYK /F /DCT /D [1 0 1 0 1 0 1 0]"
        let cmyk = try sample(cyan, fields)
        let ink = try bytes(cmyk)
        XCTAssertLessThan(ink[0], ink[1])
        XCTAssertLessThan(ink[0], ink[2])
        XCTAssertEqual(ink[3], 255)
        // The lossy YCCK stream decodes to 254 units of cyan after inversion.
        // Compare the same ink values through each lossless representation.
        let raw = fixture("BI /W 2 /H 1 /CS /DeviceCMYK /BPC 8 /F /AHx ID FE000000FE000000> EI")
        let indexed = fixture("BI /W 2 /H 1 /CS [/I /CMYK 0 <FE000000>] /BPC 1 /F /AHx ID 00> EI")
        XCTAssertEqual(try bytes(raw), ink)
        XCTAssertEqual(try bytes(indexed), ink)
        let stream = "FE000000FE000000>"
        let object = fixture("/Test Do", annotation: "/Resources << /XObject << /Test 10 0 R >> >>",
            extraObjects: ["""
                << /Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 8
                /ColorSpace /DeviceCMYK /Filter /ASCIIHexDecode /Length \(stream.utf8.count) >>
                stream
                \(stream)
                endstream
                """])
        XCTAssertEqual(try bytes(object), ink)
        let placeholder = String(repeating: "x", count: cyan.count)
        var external = fixture("/Test Do", annotation: "/Resources << /XObject << /Test 10 0 R >> >>",
            extraObjects: ["""
                << /Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 8
                /ColorSpace /DeviceCMYK /Filter /DCTDecode /Decode [1 0 1 0 1 0 1 0] /Length \(cyan.count) >>
                stream
                \(placeholder)
                endstream
                """])
        let payload = try XCTUnwrap(external.range(of: Data(placeholder.utf8)))
        external.replaceSubrange(payload, with: cyan)
        XCTAssertEqual(try bytes(external), ink)
        for (name, source, expected) in [("rgb", original, rgb), ("cmyk", cmyk, ink)] {
            let editor = try PDFEditingDocument(data: source)
            let items = try await editor.pageImages(page: 1)
            try await editor.updatePageImage(XCTUnwrap(items.first), offset: CGSize(width: 4, height: 0))
            let moved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: moved).text(1).text, "ABC")
            XCTAssertEqual(try bytes(moved), expected)
            let tile = try await PDFMetalDocument(data: moved).render(page: 1, pixels: CGSize(width: 160, height: 120))
            var pixel = [UInt8](repeating: 0, count: 4)
            tile.texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(44, 84, 1, 1), mipmapLevel: 0)
            XCTAssertEqual(Int(pixel[1]), Int(expected[1]), accuracy: 1)
            let erased = try PDFRedactedCopy(source: moved, pageCount: 1,
                regions: [1: [CGRect(x: 19, y: 21, width: 22, height: 14)]], style: .erase).data
            XCTAssertTrue(try program(erased).resources.images.isEmpty)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try moved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("inline-jpeg-\(name).pdf"))
            }
        }
    }

    @MainActor func testInlineFilterChainsAndPredictors() async throws {
        func pixels(_ body: String) throws -> [UInt8] {
            let scene = try program(fixture("BI \(body) EI"))
            return try XCTUnwrap(scene.resources.images.values.first).bytes
        }
        let tiff = "/F [/AHx /Fl] /DP [null << /Predictor 2 /Columns 4 /BitsPerComponent 2 >>]"
        XCTAssertEqual(try pixels("/W 4 /H 1 /CS /G /BPC 2 \(tiff) ID 789c0b050000560056>"),
                       [85,170,255,0].flatMap { (v: UInt8) in [v,v,v,255] })
        let gray = "/W 3 /H 1 /CS /G /BPC 16 /Filter [/ASCIIHexDecode /FlateDecode]"
        let params = "/DecodeParms [null << /Predictor 2 /Columns 3 /BitsPerComponent 16 >>]"
        XCTAssertEqual(try pixels("\(gray) \(params) ID 789c63f8cfc8f8ff3f0008050300>"),
                       [1,1,1,255, 2,2,2,255, 2,2,2,255])
        XCTAssertEqual(try pixels("/W 5 /H 1 /CS /G /BPC 8 /F /A85 ID z!!~>"),
                       Array(repeating: [UInt8(0),0,0,255], count: 5).flatMap { $0 })
        var png = fixture("BI /W 2 /H 5 /CS /G /BPC 8 /F /Fl /DP << /Predictor 15 /Columns 2 >> ID xxxxxxxxxxxxxxxxxxxxxxx EI")
        let payload = try XCTUnwrap(png.range(of: Data("xxxxxxxxxxxxxxxxxxxxxxx".utf8)))
        png.replaceSubrange(payload, with: [120, 156, 99, 224, 18, 97, 148, 227, 98, 18, 17, 97, 214, 229, 103, 17, 225, 2, 0, 6, 4, 0, 211])
        let values: [UInt8] = [10,20,30,40,50,60,70,80,90,100]
        XCTAssertEqual(try program(png).resources.images.values.first?.bytes, values.flatMap { [$0,$0,$0,255] })
        let mask = "/W 2 /H 2 /IM true /F [/AHx /Fl] /DP [null << /Predictor 2 /Columns 2 /BitsPerComponent 1 >>]"
        XCTAssertEqual(try pixels("\(mask) ID 789c73680000010200c1>"),
                       [0,0,0,255, 0,0,0,0, 0,0,0,0, 0,0,0,0])
        let body = """
            /W 2 /H 2 /CS /RGB /BPC 8 /F [/A85 /Fl]
            /DP [null << /Predictor 15 /Colors 3 /Columns 2 >>] ID Gar:AcbR?kT7M]YiBND-!$*Qm"9~>
            """
        let expected: [UInt8] = [255,0,0,255, 0,255,0,255, 0,0,255,255, 255,255,255,255]
        XCTAssertEqual(try pixels(body), expected)
        let source = fixture("q 20 0 0 20 20 20 cm BI \(body) EI Q BT /G 10 Tf 14 50 Td (ABC) Tj ET",
                             baseFont: "Helvetica")
        let editor = try PDFEditingDocument(data: source)
        let items = try await editor.pageImages(page: 1)
        try await editor.updatePageImage(XCTUnwrap(items.first), offset: CGSize(width: 4, height: 0))
        let moved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: moved).text(1).text, "ABC")
        XCTAssertEqual(try program(moved).resources.images.values.first?.bytes, expected)
        let tile = try await PDFMetalDocument(data: moved).render(page: 1, pixels: CGSize(width: 160, height: 120))
        for (x, y, green) in [(42,70,0), (62,70,255), (42,90,0), (62,90,255)] {
            var pixel = [UInt8](repeating: 0, count: 4)
            tile.texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            XCTAssertEqual(Int(pixel[1]), green, accuracy: 1)
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try moved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("inline-predictor.pdf"))
        }
        let bad = "/W 2 /H 1 /CS /G /BPC 8 "
        for suffix in ["/F /A85 ID !~>", "/F /A85 ID !z~>", "/F /A85 ID uuuuu~>",
                       "/F [/AHx /Fl] /DP [null] ID 00>",
                       "/F [/AHx /RL] ID 0141428000>",
                       "/F [/AHx /Fl] /DP [null << /Predictor 15 /Columns 2 >>] ID 789c636560000000120006>",
                       "/F /Fl /DP << /Predictor 2 /Columns 0 >> ID xx"] {
            XCTAssertThrowsError(try pixels(bad + suffix), suffix)
        }
    }

    @MainActor func testPackedImageXObjects() async throws {
        func sample(_ space: String, _ bits: Int, _ hex: String, _ fields: String = "",
                    palette: String = "FF0000FF00000000FF") -> Data {
            func stream(_ attributes: String, _ data: String) -> String {
                "<< \(attributes) /Filter /ASCIIHexDecode /Length \(data.count + 1) >>\nstream\n\(data)>\nendstream"
            }
            let image = "/Type /XObject /Subtype /Image /Width 3 /Height 2"
            return fixture("q 48 0 0 32 16 22 cm /P Do Q",
                annotation: "/Resources << /XObject << /P 10 0 R >> >>", extraObjects: [
                    stream("\(image) /ColorSpace \(space) /BitsPerComponent \(bits) \(fields)", hex),
                    stream("", palette),
                    stream("\(image) /ColorSpace /DeviceGray /BitsPerComponent 2 /Decode [1 0]", "1BE4")
                ])
        }
        func rgba(_ data: Data) throws -> [UInt8] {
            try XCTUnwrap(program(data).resources.images.values.first).bytes
        }
        let gray = sample("/DeviceGray", 2, "1BE4", "/Decode [1 0]")
        XCTAssertEqual(try rgba(gray), [255,170,85,0,85,170].flatMap { (v: UInt8) in [v,v,v,255] })
        let packed = sample("/DeviceRGB", 4, "F000F000FF00F0F0F000")
        XCTAssertEqual(Array(try rgba(packed).prefix(12)), [255,0,0,255, 0,255,0,255, 0,0,255,255])
        let rgb = sample("/DeviceRGB", 16, String(repeating: "FFFF80000000", count: 6),
                         "/SMask 12 0 R")
        XCTAssertEqual(Array(try rgba(rgb).prefix(12)), [255,128,0,255, 170,85,0,170, 85,43,0,85])
        let red = sample("/DeviceRGB", 8, String(repeating: "FF0000FF0001", count: 3),
                         "/Mask [255 255 0 0 0 0] /Decode [1 0 1 0 1 0]")
        XCTAssertEqual(Array(try rgba(red).prefix(8)), [0,0,0,0, 0,255,254,255])
        let indexed = "[/Indexed /DeviceRGB 2 11 0 R]"
        let source = sample(indexed, 2, "1B90", "/Mask [1 1]")
        let literal = sample("[/Indexed /DeviceRGB 2 <FF0000FF00000000FF>]", 2, "1B90", "/Mask [1 1]")
        let expected: [UInt8] = [255,0,0,255, 0,0,0,0, 0,0,255,255, 0,0,255,255, 0,0,0,0, 255,0,0,255]
        XCTAssertEqual(try rgba(source), expected)
        XCTAssertEqual(try rgba(literal), expected)
        let editor = try PDFEditingDocument(data: source)
        let images = try await editor.pageImages(page: 1)
        let item = try XCTUnwrap(images.first)
        try await editor.updatePageImage(item, offset: CGSize(width: 4, height: 3))
        let moved = await editor.data
        XCTAssertEqual(try rgba(moved), expected)
        let reopened = try PDFEditingDocument(data: moved)
        let updated = try await reopened.pageImages(page: 1)
        XCTAssertEqual(updated.first?.bounds, item.bounds.offsetBy(dx: 4, dy: 3))
        let image = try await PDFMetalDocument(data: source).pageImage(page: 1, width: 240)
        let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
        func pixel(_ x: Int) -> [UInt8] {
            let i = ((70 - 46) * 3 * 240 + (x - 8) * 3) * 4
            return [pixels[i + 2], pixels[i + 1], pixels[i]]
        }
        XCTAssertEqual(pixel(24), [255,0,0])
        XCTAssertEqual(pixel(40), [255,255,255])
        XCTAssertEqual(pixel(56), [0,0,255])
        let clean = try PDFRedactedCopy(source: source, pageCount: 1,
            regions: [1: [CGRect(x: 14, y: 20, width: 52, height: 36)]], style: .erase).data
        XCTAssertTrue(try program(clean).resources.images.isEmpty)
        XCTAssertNil(clean.range(of: Data("FF0000FF00000000FF".utf8)))
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try moved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("indexed-moved.pdf"))
            try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("indexed-erased.pdf"))
        }
        XCTAssertThrowsError(try program(sample(indexed, 2, "1B90", palette: "FF0000")))
        XCTAssertThrowsError(try program(sample(indexed, 2, "1B90", "/Mask [3 4]")))
        XCTAssertThrowsError(try program(sample(indexed, 2, "1B90", "/Mask [1 0]")))
        XCTAssertThrowsError(try program(sample("/DeviceRGB", 4, "F000F000F")))
        XCTAssertThrowsError(try program(sample("/DeviceGray", 3, "1B90")))
    }

    func testInlineRasterSamplesAndBoundaries() throws {
        func pixels(_ body: String) throws -> [UInt8] {
            let scene = try program(fixture("q 20 0 0 20 20 30 cm BI \(body) EI Q"))
            return try XCTUnwrap(scene.resources.images.values.first).bytes
        }
        let gray = "/W 3 /H 2 /CS /G /BPC 2 /D [1 0] /F /AHx ID 1BE4>"
        XCTAssertEqual(try pixels(gray), [255,170,85,0,85,170].flatMap { (v: UInt8) in [v,v,v,255] })
        XCTAssertEqual(try pixels("/W 2 /H 1 /CS /RGB /BPC 16 /F [/AHx] ID FFFF8000000000000000FFFF>"),
                       [255,128,0,255, 0,0,255,255])
        XCTAssertEqual(try pixels("/W 3 /H 1 /CS [/I /RGB 1 <FF00000000FF>] /BPC 1 /F /AHx ID 40>"),
                       [255,0,0,255, 0,0,255,255, 255,0,0,255])
        let header = "/W 2 /H 1 /CS /RGB /BPC 8 "
        XCTAssertEqual(try pixels(header + "ID A EI B"), [65,32,69,255, 73,32,66,255])
        var runs = fixture("BI " + header + "/F /RL ID 1234567 EI")
        let range = try XCTUnwrap(runs.range(of: Data("1234567".utf8)))
        runs.replaceSubrange(range, with: [2,255,0,0,254,127,128])
        let scene = try program(runs)
        XCTAssertEqual(scene.resources.images.values.first?.bytes, [255,0,0,255, 127,127,127,255])
        runs[range.lowerBound + 4] = 253
        XCTAssertThrowsError(try program(runs))
        for suffix in ["ID ABC", "/D [1 0] ID ABCDEF", "/IM true ID A", "/F /AHx ID FFFF>",
                       "/F /AHx ID FF00000000FF00>", "/ColorSpace /G ID AB"] {
            XCTAssertThrowsError(try pixels(header + suffix), suffix)
        }
    }

    @MainActor func testInlineImageEditingAndRedaction() async throws {
        let draw = "q 20 0 0 12 16 22 cm BI /W 2 /H 1 /CS /RGB /BPC 8 ID A EI B EI Q"
        let source = fixture(draw + " BT /G 12 Tf 20 52 Td (ABC) Tj ET", rotation: 90, baseFont: "Helvetica")
        let editor = try PDFEditingDocument(data: source)
        let images = try await editor.pageImages(page: 1)
        let image = try XCTUnwrap(images.first)
        XCTAssertEqual(image.bounds, CGRect(x: 12, y: 8, width: 12, height: 20))
        try await editor.updatePageImage(image, offset: CGSize(width: 4, height: 3))
        let moved = await editor.data
        let reopened = try PDFEditingDocument(data: moved)
        let items = try await reopened.pageImages(page: 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.bounds, image.bounds.offsetBy(dx: 4, dy: 3))
        XCTAssertEqual(try program(moved).resources.images.values.first?.bytes, [65,32,69,255, 73,32,66,255])
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        try await reopened.updatePageImage(item, replacement: PDFStampImage(XCTUnwrap(context.makeImage())))
        let replaced = await reopened.data
        XCTAssertEqual(try program(replaced).resources.images.values.first?.width, 4)
        let replacements = try await reopened.pageImages(page: 1)
        try await reopened.deletePageImage(XCTUnwrap(replacements.first))
        let deleted = await reopened.data
        XCTAssertTrue(try program(deleted).resources.images.isEmpty)
        for data in [source, moved, replaced, deleted] {
            XCTAssertEqual(try PDFReadingSnapshot(data: data).text(1).text, "ABC")
        }
        let clean = try PDFRedactedCopy(source: source, pageCount: 1,
            regions: [1: [CGRect(x: 15, y: 21, width: 22, height: 14)]], style: .erase).data
        XCTAssertTrue(try program(clean).resources.images.isEmpty)
        XCTAssertNil(clean.range(of: Data("A EI B".utf8)))
        let tile = try await PDFMetalDocument(data: source).render(page: 1, pixels: CGSize(width: 120, height: 160))
        var pixel = [UInt8](repeating: 0, count: 4)
        tile.texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(36, 26, 1, 1), mipmapLevel: 0)
        XCTAssertEqual(pixel[1], 32, accuracy: 1)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            for (label, data) in [("moved", moved), ("replaced", replaced), ("deleted", deleted), ("erased", clean)] {
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("inline-\(label).pdf"))
            }
        }
    }

    func testInlineStencilFiltersAndRowPadding() throws {
        let header = "0 1 0 rg BI /W 3 /H 2 /IM true /BPC 1 "
        let raw = fixture(header + "ID EI EI")
        let hex = fixture(header + "/Filter /ASCIIHexDecode ID 45 49> EI")
        var compressed = fixture(header + "/F /Fl ID 0123456789 EI")
        let payload = try XCTUnwrap(compressed.range(of: Data("0123456789".utf8)))
        compressed.replaceSubrange(payload, with: [120, 156, 115, 245, 4, 0, 0, 213, 0, 143])
        for sample in [raw, hex, compressed] {
            let scene = try program(sample)
            let image = try XCTUnwrap(scene.resources.images.values.first)
            let row: [UInt8] = [0,255,0,255, 0,0,0,0, 0,255,0,255]
            XCTAssertEqual(image.bytes, row + row)
        }
        compressed[payload.lowerBound + 2] ^= 1
        XCTAssertThrowsError(try program(compressed))
        for value in ["/F /AHx ID 45> EI", "/F /AHx ID 454900> EI", "/F /Fl ID xxx EI",
                      "/W 5 ID EI EI", "/D [0 .5] ID EI EI"] {
            XCTAssertThrowsError(try program(fixture(header + value)), value)
        }
    }

    func testType3RedactionRemovesWholeGlyphAndMask() throws {
        for angle in [0, 90, 180, 270] {
            func redact(_ text: String) throws -> PageProgram {
                let result = try PDFRedactedCopy(source: type3Sample(text, rotation: angle), pageCount: 1,
                    regions: [1: [CGRect(x: 16, y: 30, width: 1, height: 2)]], style: .blackout, resolution: .native)
                return try program(result.data)
            }
            let reference = try redact("[-600 (B)] TJ")
            for text in ["(AB) Tj", "(CB) Tj", "(DB) Tj"] {
                let page = try redact(text)
                XCTAssertTrue(page.resources.images.isEmpty)
                XCTAssertTrue(page.glyphs.isEmpty)
                let paths = [reference, page].map { scene in
                    scene.commands.map { command in
                        if case .path(let elements, _) = command { return elements }
                        return []
                    }.filter { !$0.isEmpty }
                }
                XCTAssertEqual(paths[0], paths[1])
            }
        }
    }

    @MainActor func testType3RejectsInvalidProceduresAndPreservesRevision() async throws {
        for procedure in ["", "0 0 m 6 0 d0", "6 0 d0 q", "7 0 d0", "6 1 d0",
                          "6 0 0 0 5 7 d1 0 g", "6 0 d0 BT /T 12 Tf (A) Tj ET",
                          "6 0 d0 BI /W 10 /H 3 /IM true ID X EI", "6 0 d0 BI /IM true /W 1 /H 1 ID X XY"] {
            XCTAssertThrowsError(try program(type3Sample("(A) Tj", first: procedure)), procedure)
        }
        let data = type3Sample("(A) Tj", second: "6 0 d0 /Missing Do")
        let editor = try PDFEditingDocument(data: data)
        let runs = try await editor.bodyRuns(page: 1)
        do {
            try await editor.correct(XCTUnwrap(runs.first), text: "B")
            XCTFail("A broken procedure cannot be published")
        } catch is PDFUnsupported {}
        let unchanged = await editor.data
        XCTAssertEqual(unchanged, data)
        let hidden = try program(type3Sample("3 Tr (AB) Tj"))
        XCTAssertTrue(hidden.procedureRanges.isEmpty)
        XCTAssertTrue(hidden.glyphs.allSatisfy { !$0.visible })
    }

    func testCFFMissingOutlinesPreserveInvisibleTextOnly() throws {
        let map = "1 beginbfchar <41> <4E2D> endbfchar"
        func sample(_ mode: Int) -> Data {
            fixture("BT /T 12 Tf 12 42 Td \(mode) Tr (A) Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: Data([1, 0]), type1C: true,
                extraObjects: [
                    """
                    << /Type /Font /Subtype /Type1 /BaseFont /Broken /FirstChar 65 /LastChar 65 /Widths [1000]
                    /FontDescriptor << /Ascent 900 /Descent -100 /FontFile3 7 0 R >> /ToUnicode 11 0 R >>
                    """,
                    "<< /Length \(map.utf8.count) >>\nstream\n\(map)\nendstream"
                ])
        }
        XCTAssertEqual(try PDFReadingSnapshot(data: sample(3)).text(1).text, "中")
        XCTAssertTrue(try program(sample(3)).commands.isEmpty)
        XCTAssertThrowsError(try program(sample(0)))
    }

    func testClassicType1BuiltInOutline() throws {
        let header = "/FontType 1 def /PaintType 0 def /FontMatrix [0.001 0 0 0.001 0 0] def " +
            "/FontBBox [0 0 500 500] def /Encoding 256 array dup 33 /box put def currentfile eexec\n"
        // Binary Type 1 subset with .notdef and a 144 x 200 rectangle at x = 50.
        let body = try XCTUnwrap(Data(base64Encoded:
            "2dZvY3D90TuhGS9/VjqAWVugHe8HJgyszOSdIdYzx0ZDkk6eYwUzaa7I9re2MgQ4xMSSfOXmU16yVILzDMThBAq74rFNKfnP6iw+PsjYpjOh2Hjd3fuyGNRb8SL+R/+vYSy4osrOvWQuWzM/tqVBhc+TExAKq8NdiYo3bl6K0j5khiU="))
        let bytes = Data(header.utf8) + body
        let hex = bytes.map { String(format: "%02X", $0) }.joined() + ">"
        let cmap = "1 beginbfchar <21> <4E2D> endbfchar"
        func sample(_ length: Int) -> Data {
            fixture("BT /T 12 Tf 12 42 Td <21> Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", extraObjects: [
                    """
                    << /Type /Font /Subtype /Type1 /BaseFont /Subset /FirstChar 33 /LastChar 33 /Widths [750]
                    /FontDescriptor << /Ascent 900 /Descent -100 /FontFile 12 0 R >> /ToUnicode 11 0 R >>
                    """,
                    "<< /Length \(cmap.utf8.count) >>\nstream\n\(cmap)\nendstream",
                    """
                    << /Length \(hex.count) /Filter /ASCIIHexDecode /Length1 \(header.utf8.count) /Length2 \(length) >>
                    stream
                    \(hex)
                    endstream
                    """
                ])
        }
        let file = sample(body.count)
        let page = try program(file)
        let fonts = try XCTUnwrap(page.resources.fonts)
        let face = try XCTUnwrap(fonts.fonts.first)
        let glyph = try XCTUnwrap(page.glyphs.first)
        let path = try XCTUnwrap(fonts.outline(glyph.id, in: face))
        guard case .move(let start) = path.first else { return XCTFail("missing Type 1 move") }
        XCTAssertEqual(start.x, 0.05, accuracy: 0.0001)
        XCTAssertEqual(try PDFReadingSnapshot(data: file).text(1).text, "中")
        XCTAssertThrowsError(try program(sample(body.count + 1)))
    }

    func testEmbeddedType1CustomEncodingUsesUnicodeAndWidths() throws {
        let cmap = "2 beginbfchar <21> <4E2D> <22> <6587> endbfchar"
        let data = fixture("BT /T 12 Tf 12 42 Td 3 Tr <2122> Tj ET",
            annotation: "/Resources << /Font << /T 10 0 R >> >>", extraObjects: [
                """
                << /Type /Font /Subtype /Type1 /BaseFont /Subset /FirstChar 33 /LastChar 34 /Widths [1000 1000]
                /FontDescriptor << /Ascent 900 /Descent -100 /FontFile 12 0 R >>
                /Encoding << /Differences [33 /gid9544 /gid20036] >> /ToUnicode 11 0 R >>
                """,
                "<< /Length \(cmap.utf8.count) >>\nstream\n\(cmap)\nendstream",
                "<< /Length 0 >>\nstream\n\nendstream"
            ])
        let reader = try PDFReadingSnapshot(data: data)
        let page = try reader.text(1)
        XCTAssertEqual(page.text, "中文")
        let line = try XCTUnwrap(page.lines(geometry: reader.geometry(1)).first)
        XCTAssertEqual(line.bounds.width, 24, accuracy: 0.01)
    }

    @MainActor func testOverprintedLabelsCollapseWithoutMovingSearchOrSelection() async throws {
        for rotation in [0, 90, 180, 270] {
            let data = fixture("""
                BT /G 8 Tf 12 54 Td (AB) Tj 0.2 0 Td (AB) Tj 0.2 0 Td (AB) Tj
                40 0 Td (AB) Tj -40 -20 Td (AA) Tj ET
                """, rotation: rotation, baseFont: "Helvetica")
            let reader = try PDFReadingDocument(data: data)
            let page = try await reader.text(1)
            XCTAssertEqual(page.text, "AB AB\nAA")
            XCTAssertTrue(page.isOverprinted(atUTF16: 0))
            XCTAssertTrue(page.isOverprinted(atUTF16: 1))
            XCTAssertFalse(page.isOverprinted(atUTF16: 3))
            XCTAssertEqual(page.clusters.map(\.glyphs), [0..<1, 1..<2, 6..<7, 7..<8, 8..<9, 9..<10])
            let hits = try await reader.find("AB")
            XCTAssertEqual(hits.count, 2)
            let first = try XCTUnwrap(hits.first), last = try XCTUnwrap(hits.last)
            let selection = try await reader.selection(from: last.end, to: first.start)
            XCTAssertEqual(selection.map(\.text), ["AB AB"])
            XCTAssertEqual(selection.first?.quads.count, 4)
            let document = try XCTUnwrap(PDFCore.PDFDocument(data: data))
            let source = try XCTUnwrap(document.page(at: 0))
            let matches = document.findString("AB")
            XCTAssertEqual(matches.count, 2)
            XCTAssertEqual(try XCTUnwrap(matches.first).bounds(for: source).minX, 12, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(matches.last).bounds(for: source).minX, 52.4, accuracy: 0.01)
            XCTAssertEqual(source.selection(for: NSRange(0..<5))?.string, "AB AB")
        }
    }

    func testOverprintPreservesAuthoredReplacementsAndInvisibleLayers() throws {
        for suffix in ["3 Tr (AB) Tj", "/Span << /ActualText (AB) >> BDC (AB) Tj EMC",
                       "/G 10 Tf (AB) Tj", "(AC) Tj"] {
            let data = fixture("BT /G 8 Tf 12 54 Td (AB) Tj 0.2 0 Td \(suffix) ET", baseFont: "Helvetica")
            let page = try PDFReadingSnapshot(data: data).text(1)
            XCTAssertEqual(page.text.filter { !$0.isWhitespace }, suffix == "(AC) Tj" ? "ABAC" : "ABAB")
        }
    }

    func testReadingLineRangesKeepRepeatedAndSupplementaryText() throws {
        let data = fixture("""
            BT /G 8 Tf 12 54 Td (AB) Tj 44 0 Td (AB) Tj
            -44 -18 Td /Span << /ActualText <FEFF0020D83DDE00000A004100420020> >> BDC (DD) Tj EMC ET
            """, rotation: 90, baseFont: "Helvetica")
        let reader = try PDFReadingSnapshot(data: data)
        let page = try reader.text(1)
        let lines = try page.lines(geometry: reader.geometry(1))
        XCTAssertEqual(lines.map(\.text), ["AB", "AB", "😀", "AB"])
        XCTAssertTrue(zip(lines, lines.dropFirst()).allSatisfy { $0.range.upperBound <= $1.range.lowerBound })
        for line in lines {
            XCTAssertEqual((page.text as NSString).substring(with: NSRange(line.range)), line.text)
            XCTAssertEqual(try page.passage(utf16: [line.range]).first?.text, line.text)
        }
    }

    func testNativeWordsUsePDFSpaceAndKeepInvisibleOCR() throws {
        for angle in [0, 90, 180, 270] {
            let data = fixture("""
                /Perceptual ri /Im Do /RelativeColorimetric ri
                BT /G 8 Tf 12 54 Td (A B) Tj 44 0 Td (C) Tj
                -44 -18 Td 3 Tr /Span << /ActualText (Two words) >> BDC (DD) Tj EMC
                0 -40 Td (OUT) Tj ET
                """, rotation: angle, baseFont: "Helvetica")
            let doc = try PDFDocumentRef(data: data)
            let words = try PDFReadingPage.nativeWords(on: XCTUnwrap(doc.page(at: 1)))
            XCTAssertEqual(words.map(\.text), ["A", "B", "C", "Two", "words"])
            guard words.count == 5 else { continue }
            XCTAssertEqual(words[0].bounds.minX, 12, accuracy: 0.001)
            XCTAssertLessThan(words[0].bounds.maxX, words[1].bounds.minX)
            XCTAssertEqual(words[2].bounds.minX, 56, accuracy: 0.001)
            XCTAssertEqual(words[3].bounds, words[4].bounds)
        }
    }

    @MainActor func testTranslationLinesPreserveUserCoordinatesAndColumnGaps() async throws {
        var reference: [CGRect]?
        for angle in [0, 90, 180, 270] {
            let data = fixture("""
                BT /G 8 Tf 12 54 Td (A B) Tj 44 0 Td (C) Tj
                -44 -18 Td /Span << /ActualText (Desk) >> BDC (DD) Tj EMC
                0 -40 Td (OUT) Tj ET
                """, rotation: angle, baseFont: "Helvetica")
            let rows = try await PDFReadingDocument(data: data).lines(1)
            XCTAssertEqual(rows.map(\.text), ["A B", "C", "Desk"])
            let boxes = rows.map(\.bounds)
            XCTAssertEqual(boxes.count, 3)
            guard boxes.count == 3 else { continue }
            XCTAssertEqual(boxes[0].minX, 12, accuracy: 0.001)
            XCTAssertEqual(boxes[1].minX, 56, accuracy: 0.001)
            XCTAssertTrue(boxes[2].contains(CGPoint(x: 13, y: 36)))
            if let reference {
                for (a, b) in zip(reference, boxes) {
                    XCTAssertEqual(a.midX, b.midX, accuracy: 0.001)
                    XCTAssertEqual(a.midY, b.midY, accuracy: 0.001)
                }
            }
            reference = boxes
        }
    }

    @MainActor func testIndependentReadingAndActions() async throws {
        let data = fixture("", annotation: """
            /Annots [
            << /Subtype /Link /Rect [8 10 48 40] /Dest [10 0 R /Fit] >>
            << /Subtype /Link /Rect [8 10 48 40] /A << /S /Launch /F (app) >> >>
            << /Subtype /Widget /Rect [8 10 48 40] /T (child) /Parent << /T (name) /FT /Tx /V (hello) >> >>
            << /Subtype /Widget /Rect [8 10 48 40] /T (pwd) /FT /Tx /Ff 8192 /V (secret) >>
            << /Subtype /Text /Rect [8 10 48 40] /F 2 >> ]
            """, second: "")
        let doc = try PDFReadingDocument(data: data)
        let annotations = try await doc.annotations(1)
        XCTAssertEqual(annotations.count, 4)
        XCTAssertEqual(annotations[0].link, .page(2))
        XCTAssertEqual(annotations[0].bounds, CGRect(x:0, y:30, width:40, height:30))
        XCTAssertNil(annotations[1].link)
        XCTAssertEqual(annotations[2].field?.name,"name.child")
        XCTAssertEqual(annotations[2].field?.value,"hello")
        XCTAssertNil(annotations[3].field?.value)
    }

    #if os(macOS)
    @MainActor func testCrossPageLigatureAndInvisibleSelection() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let data = fixture("BT /F 10 Tf 12 30 Td /Span << /ActualText <FEFF00660069> >> BDC (AB) Tj EMC ET",
            rotation: 90, font: font, second:"BT /F 10 Tf 12 30 Td 3 Tr (AB) Tj ET")
        let doc = try PDFReadingDocument(data:data)
        let page = try await doc.text(1)
        XCTAssertEqual(page.text, "fi")
        XCTAssertEqual(page.clusters.count, 1)
        XCTAssertEqual(page.clusters[0].quads.count, 2)
        let hits = try await doc.find("iA")
        let hit = try XCTUnwrap(hits.first)
        let selection = try await doc.selection(from:hit.end,to:hit.start)
        XCTAssertEqual(selection.map(\.text),["fi","A"])
        XCTAssertFalse(selection[1].quads[0].visible)
        let other = try PDFReadingDocument(data: data)
        do {
            _ = try await other.selection(from:hit.start,to:hit.end)
            XCTFail("foreign position")
        } catch is PDFUnsupported {}
    }
    #endif

    @MainActor func testAtomicEditAndReopen() async throws {
        let input = fixture("0 0 1 rg 10 10 8 8 re f",annotation: "/PrivateInfo << /Key (unknown) >>")
        let editor = try PDFEditingDocument(data: input)
        let original = await editor.revision
        let insert = PDFEdit(page: 1, action: .note(at: CGPoint(x: 20, y: 20), text: "筆記 ✓", color: .yellow))
        do {
            try await editor.apply([insert, PDFEdit(page: 1, action: .remove(index: 123))], expected: original)
            XCTFail("partial write")
        } catch {}
        let unchanged = await editor.data
        XCTAssertEqual(unchanged, input)
        try await editor.apply([insert], expected: original)
        let first = await editor.data
        XCTAssertTrue(first.starts(with: input))
        XCTAssertNotNil(first.dropFirst(input.count).range(of: Data("(unknown)".utf8)))
        let page = try program(first)
        XCTAssertTrue(page.commands.count > 2)
        let reopened = try PDFReadingDocument(data: first)
        let stored = try await reopened.annotations(1)
        XCTAssertEqual(stored.first?.contents, "筆記 ✓")
        do {
            try await editor.apply([insert], expected: original)
            XCTFail("stale write")
        } catch {}
        try await editor.apply([PDFEdit(page: 1, action: .rotate(quarterTurns: -1)),
            PDFEdit(page: 1, action: .remove(index: 0))], expected: editor.revision)
        let second = await editor.data
        let doc = try PDFReadingDocument(data: second)
        let items = try await doc.annotations(1)
        XCTAssertTrue(items.isEmpty)
        let geometry = try await doc.geometry(1)
        XCTAssertEqual(geometry.size, CGSize(width:60,height:80))
        await editor.undo()
        let undone = await editor.data
        XCTAssertEqual(undone,first)
        await editor.redo()
        let redone = await editor.data
        XCTAssertEqual(redone,second)
        let tile = try await PDFMetalDocument(data:first).render(page:1,pixels:CGSize(width:80,height:60))
        var pixel = [UInt8](repeating:0,count:4)
        tile.texture.getBytes(&pixel,bytesPerRow:4,from:MTLRegionMake2D(20,18,1,1),mipmapLevel:0)
        XCTAssertEqual(pixel[0],0)
        XCTAssertEqual(pixel[2],255)
    }

    @MainActor func testTextAppearancesAndCheckbox() async throws {
        let data = fixture("",form:"0 0 0 rg 1 1 8 8 re f",annotation:"""
            /Annots [
              << /Subtype /Widget /FT /Tx /T (label) /V (old) /MaxLen 8 /Rect [9 44 87 68] >>
              << /Subtype /Widget /FT /Btn /T (flag) /V /Off /AS /Off /Rect [10 10 20 20]
                 /AP << /N << /Yes 5 0 R /Off 5 0 R >> >> >>
            ]
            """)
        let editor = try PDFEditingDocument(data:data)
        let box = CGRect(x:15,y:30,width:60,height:25)
        try await editor.apply([
            .init(page:1,action:.setText(index:0,value:"中英 AB")),
            .init(page:1,action:.setChecked(index:1,value:true)),
            .init(page:1,action:.freeText(in:box,text:"备注",size:11,color:.red))
        ],expected:editor.revision)
        let copy = await editor.data
        let reading = try PDFReadingDocument(data:copy)
        let items = try await reading.annotations(1)
        XCTAssertEqual(items.map { $0.field?.value }, ["中英 AB","Yes",nil])
        XCTAssertEqual(items[2].contents,"备注")
        let tile = try await PDFMetalDocument(data:copy).render(page:1,pixels:CGSize(width:160,height:120))
        var pixels = [UInt8](repeating:0,count:160*120*4)
        tile.texture.getBytes(&pixels,bytesPerRow:640,from:MTLRegionMake2D(0,0,160,120),mipmapLevel:0)
        XCTAssertTrue(pixels[0..<(160*50*4)].contains(where:{$0 < 128}))
        XCTAssertTrue((60..<110).contains { y in
            (30..<150).contains { x in pixels[(160*y+x)*4+1] < 128 }
        })
        try await editor.apply([.init(page:1,action:.comment(index:2,text:"注释")),
                                .init(page:1,action:.setChecked(index:1,value:false))],expected:editor.revision)
        let revised = try PDFReadingDocument(data:await editor.data)
        let changed = try await revised.annotations(1)
        XCTAssertEqual(changed[2].contents,"注释")
        XCTAssertEqual(changed[1].field?.value,"Off")
        do {
            try await editor.apply([.init(page:1,action:.setText(index:0,value:"123456789"))],expected:editor.revision)
            XCTFail("field length")
        } catch {}
    }

    @MainActor func testMergeRemapsNamedOutlineDestinationsAndKeepsGroups() async throws {
        let book = fixture("", annotation: "/Annots [<< /Subtype /Link /Dest /last /Rect [12 12 44 44] >>]",
            second: "", catalog: """
            /Dests << /last [10 0 R /FitH 42] >>
            /Names << /Dests << /Names [(first) [3 0 R /XYZ null 52 1.5]] >> >>
            /Outlines << /First << /Title (Top) /Dest /last /Count -1
                /First << /Title (Child) /A << /S /GoTo /D (first) >> >> >> >>
            """)
        let last = fixture("", rotation: 90)
        let merged = try PDFEditingDocument.merging([("一", book), ("二", book), ("三", last)])
        XCTAssertFalse(merged.starts(with: book))
        let pdf = try PDFReadingDocument(data: merged)
        XCTAssertEqual(pdf.count, 5)
        let entries = try await pdf.outline()
        XCTAssertEqual(entries.map(\.title), ["一", "Top", "Child", "二", "Top", "Child", "三"])
        XCTAssertEqual(entries.map(\.level), [0, 1, 2, 0, 1, 2, 0])
        XCTAssertEqual(entries.map(\.link), [.page(1), .page(2), .page(1), .page(3), .page(4), .page(3), .page(5)])
        let link = try await pdf.annotations(3).first
        XCTAssertEqual(link?.link, .page(4))
        let saved = try PDFEditingDocument.editingOutline(merged, edit: .rename(path: [1, 0], expected: "Top", title: "改"))
        let revised = try await PDFReadingDocument(data: saved).outline()
        XCTAssertEqual(revised.map(\.title), ["一", "Top", "Child", "二", "改", "Child", "三"])
        XCTAssertThrowsError(try PDFEditingDocument.merging([("one", book)]))
        XCTAssertThrowsError(try PDFEditingDocument.merging([("one", book), ("two", fixture("", catalog: "/Perms << >>"))]))
    }

    @MainActor func testSharedWidgetEditsAcrossPages() async throws {
        func sample(_ extra: String = "", kids: String = "13 0 R 14 0 R",
                    checkbox: String = "", flags: Int = 0) -> Data {
            fixture("", annotation: "/Annots [13 0 R 16 0 R]", second: "",
                secondAnnotation: "/Annots [14 0 R 17 0 R]", catalog: "/AcroForm << /Fields [18 0 R 15 0 R] >>",
                extraObjects: [
                    "<< /Parent 18 0 R /T (Label) /V (old) /Kids [\(kids)] >>",
                    "<< /Subtype /Widget /Parent 12 0 R /F 4 /P 3 0 R /Rect [12 44 80 64] >>",
                    "<< /Subtype /Widget /Parent 12 0 R /P 10 0 R /Rect [8 24 86 54] /Q 2 \(extra) >>",
                    "<< /FT /Btn /T (Flag) /V /Off /Kids [16 0 R 17 0 R] >>",
                    "<< /Subtype /Widget /Parent 15 0 R /P 3 0 R /Rect [12 15 26 29] /AS /Off >>",
                    "<< /Subtype /Widget /Parent 15 0 R /P 10 0 R /Rect [8 4 24 20] /AS /Off \(checkbox) >>",
                    "<< /FT /Tx /T (Group) /Ff \(flags) /MaxLen 8 /Kids [12 0 R] >>"
                ])
        }
        let source = sample()
        let editor = try PDFEditingDocument(data: source)
        let text = PDFEdit(page: 2, action: .setText(index: 0, value: "跨页 AB"))
        let check = PDFEdit(page: 1, action: .setChecked(index: 1, value: true))
        try await editor.apply([text, check], expected: editor.revision)
        let saved = await editor.data
        XCTAssertTrue(saved.starts(with: source))
        let reader = try PDFReadingDocument(data: saved)
        let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: saved as CFData)!))
        var appearances = [Data]()
        for n in 1...2 {
            let fields = try await reader.annotations(n).compactMap(\.field)
            XCTAssertEqual(fields.map(\.name), ["Group.Label", "Flag"])
            XCTAssertEqual(fields.map(\.value), ["跨页 AB", "Yes"])
            try withExtendedLifetime(doc) {
                let items = try XCTUnwrap(list(try XCTUnwrap(doc.page(at: n)?.dictionary), "Annots"))
                var entry: Dict?
                XCTAssertTrue(CGPDFArrayGetDictionary(items, 0, &entry))
                let widget = try XCTUnwrap(entry)
                XCTAssertFalse(has(widget, "V"))
                let normal = try XCTUnwrap(stream(try XCTUnwrap(dict(widget, "AP")), "N"))
                appearances.append(try decoded(normal))
                XCTAssertTrue(CGPDFArrayGetDictionary(items, 1, &entry))
                XCTAssertEqual(PDFCoreTests.name(try XCTUnwrap(entry), "AS"), "Yes")
            }
            let image = try await PDFMetalDocument(data: saved).pageImage(page: n, width: 240)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            XCTAssertTrue(bytes.contains { $0 < 100 })
        }
        XCTAssertNotEqual(appearances[0], appearances[1])
        await editor.undo()
        let undone = await editor.data
        XCTAssertEqual(undone, source)
        await editor.redo()
        let redone = await editor.data
        XCTAssertEqual(redone, saved)
        let reopened = try PDFEditingDocument(data: saved)
        try await reopened.apply([.init(page: 1, action: .setText(index: 0, value: "再次修改")),
                                  .init(page: 2, action: .setChecked(index: 1, value: false))], expected: reopened.revision)
        let revised = await reopened.data
        let after = try PDFReadingDocument(data: revised)
        for n in 1...2 {
            let fields = try await after.annotations(n).compactMap(\.field)
            XCTAssertEqual(fields.map(\.value), ["再次修改", "Off"])
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            for (key, data) in [("on", saved), ("off", revised)] {
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("shared-fields-\(key).pdf"))
            }
        }
        let conflict = PDFEdit(page: 1, action: .setText(index: 0, value: "other"))
        XCTAssertThrowsError(try PDFEditingDocument(data: sample(kids: "13 0 R 14 0 R 13 0 R"))) {
            XCTAssertTrue($0 is PDFReadOnly)
        }
        for (input, edits) in [(sample("/F 128"), [check, conflict]), (sample(flags: 1), [text]),
                               (sample("/MaxLen 2"), [check, conflict]),
                               (sample(checkbox: "/AP << /N << /Off 5 0 R /Other 5 0 R >> >>"), [check]),
                               (source, [text, conflict])] {
            let invalid = try PDFEditingDocument(data: input)
            let revision = await invalid.revision
            do {
                try await invalid.apply(edits, expected: revision)
                XCTFail("invalid shared widget transaction")
            } catch {}
            let unchanged = await invalid.data
            let current = await invalid.revision
            XCTAssertEqual(unchanged, input)
            XCTAssertEqual(current, revision)
        }
    }

    @MainActor func testExportMultilingualTextWidgets() async throws {
        let original = try stringToken("中文 AB")
        let password = try stringToken("密码")
        let source = fixture("", annotation: "/Annots [12 0 R 14 0 R 15 0 R]", second: "",
            catalog: "/AcroForm << /Fields [13 0 R 14 0 R 15 0 R] >>", extraObjects: [
                "<< /Subtype /Widget /F 4 /Parent 13 0 R /Rect [10 44 86 68] /P 3 0 R >>",
                "<< /FT /Tx /T (Label) /V \(original) /Kids [12 0 R] /Q 1 >>",
                "<< /Subtype /Widget /FT /Tx /T (Secret) /Ff 8192 /V \(password) /Rect [10 12 42 30] >>",
                "<< /Subtype /Widget /FT /Tx /T (Custom) /V \(original) /Rect [46 12 84 30] /AP << /N 5 0 R >> >>"
            ])
        let editor = try PDFEditingDocument(data: source)
        let revision = await editor.revision
        let parts = try await editor.split(before: 2, expected: revision)
        let all = try await editor.exportPages([1, 2], expected: revision)
        let unchanged = await editor.data
        XCTAssertEqual(unchanged, source)
        XCTAssertNil(parts.later.range(of: Data(original.utf8)))
        for data in [parts.earlier, all] {
            let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: data as CFData)!))
            try withExtendedLifetime(doc) {
                let items = try XCTUnwrap(list(try XCTUnwrap(doc.page(at: 1)?.dictionary), "Annots"))
                func widget(_ i: Int) throws -> Dict {
                    var value: Dict?
                    XCTAssertTrue(CGPDFArrayGetDictionary(items, i, &value))
                    return try XCTUnwrap(value)
                }
                let normal = try XCTUnwrap(stream(try XCTUnwrap(dict(widget(0), "AP")), "N"))
                XCTAssertGreaterThan(try decoded(normal).count, 100)
                XCTAssertNil(try dict(widget(1), "AP"))
                let existing = try XCTUnwrap(stream(try XCTUnwrap(dict(widget(2), "AP")), "N"))
                XCTAssertTrue(try decoded(existing).isEmpty)
            }
            let reader = try PDFReadingDocument(data: data)
            let values = try await reader.annotations(1)
            XCTAssertEqual(values.first?.field?.value, "中文 AB")
            XCTAssertNil(values[1].field?.value)
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            XCTAssertTrue(bytes.prefix(240 * 70 * 4).contains { $0 < 100 })
        }
        let reopened = try PDFEditingDocument(data: parts.earlier)
        try await reopened.apply([.init(page: 1, action: .setText(index: 0, value: "修改后"))], expected: reopened.revision)
        let changed = await reopened.data
        let annotations = try await PDFReadingDocument(data: changed).annotations(1)
        XCTAssertEqual(annotations.first?.field?.value, "修改后")
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            for (key, data) in [("export", parts.earlier), ("edited", changed)] {
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("widget-\(key).pdf"))
            }
        }
    }

    func testExportPreservesInheritedFormFonts() throws {
        func export(_ parent: String = "", _ defaults: String = "", type: String = "Tx") throws -> Data {
            let data = fixture("", annotation: "/Annots [12 0 R]", second: "",
                catalog: "/AcroForm << /Fields [13 0 R] /DR 14 0 R \(defaults) >>", extraObjects: [
                    "<< /Subtype /Widget /Parent 13 0 R /Rect [10 20 52 34] /P 3 0 R >>",
                    "<< /T (Note) /FT /\(type) /Kids [12 0 R] /V (text) \(parent) >>",
                    "<< /Font << /SynomancerHelv 15 0 R >> /ProcSet [/PDF /Text] >>",
                    "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>"
                ])
            return try PDFEditingDocument.retaining(data, pages: [1])
        }
        for type in ["Tx", "Ch"] {
            let data = try export(type: type)
            XCTAssertNotNil(data.range(of: Data("(/SynomancerHelv1 0 Tf 0 g)".utf8)))
            let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: data as CFData)!))
            try withExtendedLifetime(doc) {
                let form = try XCTUnwrap(dict(try XCTUnwrap(doc.catalog), "AcroForm"))
                let resources = try XCTUnwrap(dict(form, "DR"))
                XCTAssertNotNil(list(resources, "ProcSet"))
                let fonts = try XCTUnwrap(dict(resources, "Font"))
                XCTAssertEqual(PDFCoreTests.name(try XCTUnwrap(dict(fonts, "SynomancerHelv")), "BaseFont"), "Courier")
                XCTAssertEqual(PDFCoreTests.name(try XCTUnwrap(dict(fonts, "SynomancerHelv1")), "BaseFont"), "Helvetica")
            }
        }
        let style = "/DA (/SynomancerHelv 11 Tf 0 g)"
        for output in [try export(style), try export("", style)] {
            XCTAssertNil(output.range(of: Data("SynomancerHelv1".utf8)))
            XCTAssertNotNil(output.range(of: Data("(/SynomancerHelv 11 Tf 0 g)".utf8)))
        }
    }

    @MainActor func testChoiceFieldsAndAppearances() async throws {
        let options = try "/Opt [[(east) \(stringToken("东区"))] [(west) \(stringToken("西区"))] (South) [(west) (Other)]]"
        let source = fixture("", annotation: "/Annots [12 0 R 14 0 R]", second: "",
            secondAnnotation: "/Annots [15 0 R]", catalog: "/AcroForm << /Fields [12 0 R 13 0 R] /DA (/Helv 8 Tf 0 g) >>",
            extraObjects: [
                "<< /Subtype /Widget /FT /Ch /T (Combo) /Ff 393216 /Rect [10 51 86 69] \(options) /V (east) >>",
                "<< /FT /Ch /T (List) /Ff 2097152 /Kids [14 0 R 15 0 R] \(options) /V (west) /I [3] >>",
                "<< /Subtype /Widget /Parent 13 0 R /Rect [10 11 86 49] >>",
                "<< /Subtype /Widget /Parent 13 0 R /Rect [10 10 86 76] >>"
            ])
        func choices(_ data: Data, _ page: Int = 1) async throws -> [PDFChoiceField] {
            let items = try await PDFReadingDocument(data: data).annotations(page)
            return try items.map { try XCTUnwrap($0.field?.choice) }
        }
        let original = try await choices(source)
        XCTAssertEqual(original[0].labels, ["东区"])
        XCTAssertEqual(original[1].labels, ["Other"])
        let editor = try PDFEditingDocument(data: source)
        try await editor.apply([.init(page: 1, action: .setChoice(index: 0, indices: [1])),
                                .init(page: 2, action: .setChoice(index: 0, indices: [3, 0]))], expected: editor.revision)
        let selected = await editor.data
        let first = try await choices(selected)
        let second = try await choices(selected, 2)
        XCTAssertEqual(first[0].labels, ["西区"])
        XCTAssertEqual(first[1].indices, [0, 3])
        XCTAssertEqual(first[1].labels, ["东区", "Other"])
        XCTAssertEqual(second[0], first[1])
        let image = try await PDFMetalDocument(data: selected).pageImage(page: 2, width: 288)
        let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
        XCTAssertTrue(bytes.contains { $0 < 80 })
        let reopened = try PDFEditingDocument(data: selected)
        for action in [PDFPageEdit.setChoice(index: 0, indices: [0, 1]), .setChoice(index: 1, indices: [1, 1]),
                       .setChoice(index: 1, indices: [-1]), .setChoice(index: 0, indices: [4]),
                       .setText(index: 1, value: "unknown")] {
            do {
                try await reopened.apply([.init(page: 1, action: action)], expected: reopened.revision)
                XCTFail("invalid choice")
            } catch {}
        }
        let unchanged = await reopened.data
        XCTAssertEqual(unchanged, selected)
        try await reopened.apply([.init(page: 1, action: .setText(index: 0, value: "自定义")),
                                  .init(page: 1, action: .setChoice(index: 1, indices: []))], expected: reopened.revision)
        let changed = await reopened.data
        let custom = try await choices(changed)
        XCTAssertEqual(custom[0].customText, "自定义")
        XCTAssertEqual(custom[1].indices, [])
        await reopened.undo()
        let undone = await reopened.data
        XCTAssertEqual(undone, selected)
        await reopened.redo()
        let redone = await reopened.data
        XCTAssertEqual(redone, changed)
        if let output = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            for (key, bytes) in [("selected", selected), ("custom", changed)] {
                try bytes.write(to: URL(fileURLWithPath: output).appendingPathComponent("choice-\(key).pdf"))
            }
        }
    }

    @MainActor func testCrossPageRadioSelection() async throws {
        func sample(flags: Int = 32768, second: String = "", same: Bool = false, custom: Bool = false) -> Data {
            let a = custom ? "/AP << /N << /Off 5 0 R /North#20East 5 0 R >> >>" : ""
            let b = custom && !same ? "/AP << /N << /Off 5 0 R /South#2FWest 5 0 R >> >>" : a
            return fixture("", annotation: "/Annots [13 0 R]", second: "",
                secondAnnotation: "/Annots [14 0 R]", catalog: "/AcroForm << /Fields [12 0 R] >>", extraObjects: [
                    "<< /FT /Btn /Ff \(flags) /T (Route) /Kids [13 0 R 14 0 R] /V /Off >>",
                    "<< /Subtype /Widget /Parent 12 0 R /P 3 0 R /Rect [20 22 40 42] /AS /Off \(a) >>",
                    "<< /Subtype /Widget /Parent 12 0 R /P 10 0 R /Rect [46 26 70 50] /AS /Off \(b) \(second) >>"
                ])
        }
        func change(_ editor: PDFEditingDocument, _ page: Int, _ selected: Bool) async throws {
            try await editor.apply([.init(page: page, action: .setChecked(index: 0, value: selected))],
                                   expected: editor.revision)
        }
        func verify(_ data: Data, _ states: [Bool], _ value: String) async throws {
            let doc = try PDFReadingDocument(data: data)
            for page in 1...2 {
                let items = try await doc.annotations(page)
                let field = try XCTUnwrap(items.first?.field)
                XCTAssertTrue(field.isRadioButton)
                XCTAssertFalse(field.isCheckbox)
                XCTAssertEqual(field.isSelected, states[page - 1])
                XCTAssertEqual(field.value, value)
            }
        }
        let source = sample()
        let editor = try PDFEditingDocument(data: source)
        try await change(editor, 1, true)
        let first = await editor.data
        try await verify(first, [true, false], "0")
        let reopened = try PDFEditingDocument(data: first)
        try await change(reopened, 2, true)
        let switched = await reopened.data
        try await verify(switched, [false, true], "1")
        for page in 1...2 {
            let image = try await PDFMetalDocument(data: switched).pageImage(page: page, width: page == 1 ? 240 : 288)
            let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
            let offset = (page == 1 ? 114 * 240 + 66 : 126 * 288 + 174) * 4
            XCTAssertEqual(pixels[offset], page == 1 ? 255 : 0)
        }
        try await change(reopened, 2, false)
        try await verify(await reopened.data, [false, false], "Off")
        await reopened.undo()
        let undone = await reopened.data
        XCTAssertEqual(undone, switched)
        await reopened.redo()
        try await verify(await reopened.data, [false, false], "Off")
        for unison in [false, true] {
            let grouped = try PDFEditingDocument(data: sample(flags: 32768 | (unison ? 33554432 : 0), same: true, custom: true))
            try await change(grouped, 2, true)
            try await verify(await grouped.data, [unison, true], "North East")
        }
        let required = try PDFEditingDocument(data: sample(flags: 49152, custom: true))
        try await change(required, 2, true)
        let selected = await required.data
        try await verify(selected, [false, true], "South/West")
        do { try await change(required, 2, false); XCTFail("NoToggleToOff") } catch {}
        let unchanged = await required.data
        XCTAssertEqual(unchanged, selected)
        try await change(required, 1, true)
        try await verify(await required.data, [true, false], "North East")
        for bad in [sample(second: "/F 128"), sample(second: "/AP << /N << /Off 5 0 R >> >>")] {
            let locked = try PDFEditingDocument(data: bad)
            do { try await change(locked, 1, true); XCTFail("invalid radio group") } catch {}
            let original = await locked.data
            XCTAssertEqual(original, bad)
        }
        if let output = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            for (name, data) in [("first", first), ("second", switched), ("none", await reopened.data)] {
                try data.write(to: URL(fileURLWithPath: output).appendingPathComponent("radio-\(name).pdf"))
            }
        }
    }

    @MainActor func testRemoveSavedWidgets() async throws {
        func sample(_ flags: Int = 0, second: Int = 14) -> Data {
            fixture("", annotation: "/Annots [13 0 R]", second: "",
                secondAnnotation: "/Annots [\(second) 0 R]", catalog: "/AcroForm 15 0 R", extraObjects: [
                    "<< /FT /Btn /Ff \(32768 | flags) /T (Route) /Kids [13 0 R 14 0 R] /Opt [(A) (B)] /V /B /DV /B >>",
                    "<< /Subtype /Widget /Parent 12 0 R /Rect [20 22 32 34] /AS /Off /AP << /N << /Off 5 0 R /A 5 0 R >> >> >>",
                    "<< /Subtype /Widget /Parent 12 0 R /Rect [20 22 32 34] /AS /B /AP << /N << /Off 5 0 R /B 5 0 R >> >> >>",
                    "<< /Fields [12 0 R] >>"
                ])
        }
        let first = PDFEdit(page: 1, action: .remove(index: 0))
        let last = PDFEdit(page: 2, action: .remove(index: 0))
        for source in [sample(1), sample(second: 13)] {
            let editor = try PDFEditingDocument(data: source)
            do {
                try await editor.apply([first], expected: editor.revision)
                XCTFail("Removed protected or multiply referenced widget")
            } catch {
                let bytes = await editor.data
                XCTAssertEqual(bytes, source)
            }
        }
        let editor = try PDFEditingDocument(data: sample())
        try await editor.apply([last], expected: editor.revision)
        let saved = await editor.data
        let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: saved as CFData)!))
        try withExtendedLifetime(doc) {
            let form = try XCTUnwrap(dict(try XCTUnwrap(doc.catalog), "AcroForm"))
            let roots = try XCTUnwrap(list(form, "Fields"))
            var root: Dict?
            XCTAssertTrue(CGPDFArrayGetDictionary(roots, 0, &root))
            let field = try XCTUnwrap(root)
            for key in ["V", "DV"] { XCTAssertEqual(PDFCoreTests.name(field, key), "Off") }
            for key in ["Kids", "Opt"] { XCTAssertEqual(CGPDFArrayGetCount(try XCTUnwrap(list(field, key))), 1) }
        }
        try await editor.apply([first], expected: editor.revision)
        let bytes = await editor.data
        let empty = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: bytes as CFData)!))
        XCTAssertNil(dict(try XCTUnwrap(empty.catalog), "AcroForm"))
    }

    @MainActor func testExportPrunesDiscardedWidgetsAndRadioValues() async throws {
        let data = fixture("", annotation: "/Annots [13 0 R 15 0 R]", second: "",
            secondAnnotation: "/Annots [14 0 R]", catalog: "/AcroForm 16 0 R", extraObjects: [
                "<< /FT /Btn /Ff 32768 /T (Route) /Kids [13 0 R 14 0 R] /Opt [(A) (B)] /V /B /DV /A >>",
                "<< /Subtype /Widget /Parent 12 0 R /P 3 0 R /Rect [20 22 32 34] /AS /Off /AP << /N << /Off 5 0 R /A 5 0 R >> >> >>",
                "<< /Subtype /Widget /Parent 12 0 R /P 10 0 R /Rect [20 22 32 34] /AS /B /AP << /N << /Off 5 0 R /B 5 0 R >> >> >>",
                "<< /Subtype /Widget /P 3 0 R /FT /Tx /T (Note) /V (only-on-first) /Rect [10 40 50 50] >>",
                "<< /Fields [12 0 R 15 0 R] >>"
            ])
        let editor = try PDFEditingDocument(data: data)
        let id = await editor.revision
        for (boundary, revision) in [(1, id), (3, id), (2, UUID())] {
            do {
                _ = try await editor.split(before: boundary, expected: revision)
                XCTFail("Accepted invalid split or stale revision")
            } catch is PDFUnsupported {}
        }
        let parts = try await editor.split(before: 2, expected: id)
        for number in 1...2 {
            let bytes = number == 1 ? parts.earlier : parts.later
            let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: bytes as CFData)!))
            try withExtendedLifetime(doc) {
                let form = try XCTUnwrap(dict(try XCTUnwrap(doc.catalog), "AcroForm"))
                let fields = try XCTUnwrap(list(form, "Fields"))
                XCTAssertEqual(CGPDFArrayGetCount(fields), number == 1 ? 2 : 1)
                var root: Dict?
                XCTAssertTrue(CGPDFArrayGetDictionary(fields, 0, &root))
                let field = try XCTUnwrap(root)
                XCTAssertEqual(PDFCoreTests.name(field, "V"), number == 1 ? "Off" : "B")
                XCTAssertEqual(PDFCoreTests.name(field, "DV"), number == 1 ? "A" : "Off")
                XCTAssertEqual(CGPDFArrayGetCount(try XCTUnwrap(list(field, "Opt"))), 1)
                let kids = try XCTUnwrap(list(field, "Kids"))
                XCTAssertEqual(CGPDFArrayGetCount(kids), 1)
                var widget: Dict?
                XCTAssertTrue(CGPDFArrayGetDictionary(kids, 0, &widget))
                let kept = try XCTUnwrap(widget)
                XCTAssertEqual(dict(kept, "P"), doc.page(at: 1)?.dictionary)
                XCTAssertEqual(PDFCoreTests.name(kept, "AS"), number == 1 ? "Off" : "B")
                XCTAssertEqual(bytes.range(of: Data("only-on-first".utf8)) != nil, number == 1)
            }
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try bytes.write(to: URL(fileURLWithPath: dir).appendingPathComponent("split-form-\(number).pdf"))
            }
        }
        let current = await editor.revision
        XCTAssertEqual(current, id)
        let solo = fixture("", annotation: "/Annots [12 0 R]", second: "",
                           catalog: "/AcroForm << /Fields [12 0 R] >>", extraObjects: [
                            "<< /Subtype /Widget /FT /Tx /T (Only) /Rect [10 20 40 40] /P 3 0 R >>"
                           ])
        let trimmed = try PDFEditingDocument.retaining(solo, pages: [2])
        let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: trimmed as CFData)!))
        try withExtendedLifetime(doc) {
            XCTAssertNil(dict(try XCTUnwrap(doc.catalog), "AcroForm"))
        }
    }

    @MainActor func testViewerInsertsFileAndExportsSelectionWithoutHistory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = fixture("% omitted-host-artwork", second: "% omitted-tail")
        let incoming = fixture("BT /F 10 Tf 12 22 Td (A) Tj ET", rotation: 90, second: "",
                               catalog: "/PageLabels << /Nums [0 << /S /r /St 5 >>] >>", baseFont: "Helvetica")
        let file = dir.appendingPathComponent("host.pdf")
        let other = dir.appendingPathComponent("source.pdf")
        try host.write(to: file)
        try incoming.write(to: other)
        let access = PDFViewerFileAccess(readEdition: { (try Data(contentsOf: file), host.count) },
                                         write: { _, data, _ in try data.write(to: file, options: .atomic) })
        let model = ViewerModel()
        await model.open(file, initial: 1, access: access)
        let original = try XCTUnwrap(model.current)
        model.insertPDF(other, after: 1, revision: original.id)
        for _ in 0..<500 where model.operation { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.displayPage, 2)
        let revision = try XCTUnwrap(model.current)
        XCTAssertEqual(revision.sourcePages, [1, nil, nil, 2])
        XCTAssertTrue(model.dirty)
        let editor = try XCTUnwrap(revision.editor)
        let exported = try await editor.exportPages([2, 3], expected: revision.id)
        let selected = try XCTUnwrap(PDFDocument(data: exported))
        XCTAssertEqual(selected.pageCount, 2)
        XCTAssertEqual(selected.page(at: 0)?.rotation, 90)
        XCTAssertEqual(selected.page(at: 0)?.string, "A")
        XCTAssertEqual(selected.page(at: 0)?.label, "v")
        XCTAssertNil(exported.range(of: Data("omitted-host-artwork".utf8)))
        XCTAssertNil(exported.range(of: Data("omitted-tail".utf8)))
        XCTAssertNil(exported.range(of: Data("/Prev ".utf8)))
        do {
            try await editor.insertPages(from: incoming, after: 1, expected: original.id)
            XCTFail("Accepted stale import")
        } catch is PDFUnsupported {}
        let same = await editor.revision
        XCTAssertEqual(same, revision.id)
        XCTAssertTrue(model.dirty)
        await model.save()
        let saved = try await ViewerRevision.open(file, access: access)
        XCTAssertEqual(saved.sourcePages, revision.sourcePages)
        XCTAssertEqual(try Data(contentsOf: other), incoming)
        await editor.undo()
        let undone = await editor.data
        XCTAssertEqual(undone, host)
        await editor.redo()
        let redone = await editor.data
        XCTAssertEqual(redone, revision.copy.data)
    }

    func testPageCopyCompletesOnlyUnambiguousEmptyFlateForms() throws {
        let empty = Data([0x48, 0x89, 3, 0])
        let complete = empty + Data([0, 0, 0, 1])
        for body in [empty, complete, Data([0x48, 0x88, 3, 0]), Data([0x48, 0x89, 3, 1])] {
            let marker = String(repeating: "X", count: body.count)
            var source = fixture("/Fm Do", form: marker)
            let matrix = try XCTUnwrap(source.range(of: Data("/Matrix [1 0 0 1 8 10]".utf8)))
            let filter = "/Filter /FlateDecode".padding(toLength: matrix.count, withPad: " ", startingAt: 0)
            source.replaceSubrange(matrix, with: filter.utf8)
            let payload = try XCTUnwrap(source.range(of: Data(marker.utf8)))
            source.replaceSubrange(payload, with: body)
            let expected = body == empty ? complete : body
            let stream = Data("\nstream\n".utf8) + expected + Data("\nendstream".utf8)
            let extracted = try XCTUnwrap(PDFDocument(data: source)?.page(at: 0)?.dataRepresentation)
            let inserted = try PDFEditingDocument.inserting(source, into: fixture(""), after: 1)
            for copy in [extracted, inserted] {
                XCTAssertNotNil(copy.range(of: stream))
                XCTAssertNotNil(PDFDocument(data: copy))
            }
        }
    }

    @MainActor func testInsertPageGraphWithCollidingNamesAndBinaryContent() async throws {
        let host = fixture("", second: "", catalog: "/Names << /Dests << /Names [(here) [3 0 R /Fit]] >> >>")
        let source = fixture("BT /F 10 Tf 12 22 Td (A) Tj ET", rotation: 90,
                             annotation: "/Annots [12 0 R]", second: "",
                             catalog: "/PageLabels << /Nums [0 << /S /r /St 5 >>] >> /Names << /Dests << /Names [(here) [10 0 R /Fit]] >> >>",
                             baseFont: "Helvetica", extraObjects: [
                                "<< /Subtype /Link /Rect [12 20 24 30] /A << /S /GoTo /D (here) >> >>"
                             ])
        let inserted = try PDFEditingDocument.inserting(source, into: host, after: 1)
        XCTAssertTrue(inserted.starts(with: host))
        let pdf = try PDFReadingDocument(data: inserted)
        let links = try await pdf.annotations(2)
        let labels = await pdf.pageLabels()
        let text = try await pdf.text(2)
        let geometry = try await pdf.geometry(2)
        XCTAssertEqual(labels, ["1", "v", "vi", "4"])
        XCTAssertEqual(links.first?.link, .page(3))
        XCTAssertEqual(geometry.rotation, 90)
        XCTAssertEqual(text.text, "A")
        let nested = fixture("", second: "", branches: true)
        let added = try PDFEditingDocument.inserting(nested, into: source, after: 1)
        let reader = try PDFReadingSnapshot(data: added)
        XCTAssertEqual(try reader.geometry(2).rotation, 90)
        XCTAssertEqual(try reader.geometry(3).rotation, 0)
        let payload = "binary endstream endobj 22 0 R"
        let stream = "<< /Length 11 0 R >>\nstream\n" + payload + "\nendstream"
        let withStream = fixture("", annotation: "/PrivateData 10 0 R",
                                 extraObjects: [stream, String(payload.utf8.count)])
        let copied = try PDFEditingDocument.inserting(withStream, into: host, after: 1)
        XCTAssertNotNil(copied.dropFirst(host.count).range(of: Data(payload.utf8)))
        let bad = fixture("", annotation: "/PrivateData 10 0 R", extraObjects: [stream, "1"])
        XCTAssertThrowsError(try PDFEditingDocument.inserting(bad, into: host, after: 1))
        let protected = fixture("", catalog: "/Perms << >>")
        XCTAssertThrowsError(try PDFEditingDocument.inserting(protected, into: host, after: 1))
        XCTAssertThrowsError(try PDFEditingDocument.inserting(source, into: protected, after: 1))
        XCTAssertThrowsError(try PDFEditingDocument.inserting(source, into: host, after: 0))
    }

    @MainActor func testRetainedPagesPruneLinksAndKeepOutlineChildren() async throws {
        let catalog = """
            /OpenAction [10 0 R /Fit] /Outlines 12 0 R
            /Dests << /gone [10 0 R /Fit] >>
            /Names << /Dests << /Kids [16 0 R 17 0 R] >> >>
            /PageLabels << /Nums [0 << /S /r /St 4 >>] >>
            """
        let data = fixture("", annotation: "/Annots [18 0 R 19 0 R 20 0 R 21 0 R]", second: "", catalog: catalog,
            extraObjects: [
                "<< /First 13 0 R /Last 15 0 R /Count 3 >>",
                "<< /Title (Heading) /Parent 12 0 R /First 14 0 R /Last 14 0 R /Count 1 /Next 15 0 R /Dest /gone >>",
                "<< /Title (Kept) /Parent 13 0 R /Dest (stay) >>",
                "<< /Title (Lost) /Parent 12 0 R /Prev 13 0 R /A << /S /GoTo /D (gone) >> >>",
                "<< /Names [<676f6e65> [10 0 R /Fit]] /Limits [(gone) (gone)] >>",
                "<< /Names [(stay) << /D [3 0 R /Fit] >>] /Limits [(stay) (stay)] >>",
                "<< /Subtype /Link /Rect [12 20 24 30] /Dest [10 0 R /Fit] >>",
                "<< /Subtype /Link /Rect [12 30 24 40] /Dest /gone >>",
                "<< /Subtype /Link /Rect [12 40 24 50] /A << /S /GoTo /D (g\\157ne) >> >>",
                "<< /Subtype /Link /Rect [12 50 24 60] /Dest (stay) >>"
            ])
        let saved = try PDFEditingDocument.retaining(data, pages: [1])
        XCTAssertTrue(saved.starts(with: data))
        let pdf = try PDFReadingDocument(data: saved)
        let entries = try await pdf.outline()
        XCTAssertEqual(entries.map(\.title), ["Heading", "Kept"])
        XCTAssertEqual(entries.map(\.level), [0, 1])
        XCTAssertEqual(entries.map(\.link), [nil, .page(1)])
        let links = try await pdf.annotations(1)
        XCTAssertEqual(links.map(\.link), [.page(1)])
        let labels = await pdf.pageLabels()
        XCTAssertEqual(labels, ["iv"])
        let tail = String(decoding: saved.dropFirst(data.count), as: UTF8.self)
        XCTAssertFalse(tail.contains("/OpenAction"))
        XCTAssertFalse(tail.contains("/Next "))
        for selection in [[], [0], [1, 1], [3]] {
            XCTAssertThrowsError(try PDFEditingDocument.retaining(data, pages: selection))
        }
        let unknown = fixture("", second: "", catalog: "/Extra [10 0 R]")
        XCTAssertThrowsError(try PDFEditingDocument.retaining(unknown, pages: [1]))
        let nested = fixture("", second: "", branches: true)
        let remaining = try PDFEditingDocument.retaining(nested, pages: [1])
        XCTAssertEqual(try PDFReadingSnapshot(data: remaining).geometry(1).rotation, 90)
    }

    func testJournalPageOrderAndBlankGeometry() throws {
        let original = fixture("", second: "", branches: true)
        for order in [[1, 1], [1], [2, 3], [0, 1]] {
            XCTAssertThrowsError(try PDFEditingDocument.reordering(original, pages: order))
        }
        XCTAssertEqual(try PDFEditingDocument.reordering(original, pages: [1, 2]), original)
        let moved = try PDFEditingDocument.reordering(original, pages: [2, 1])
        XCTAssertTrue(moved.starts(with: original))
        let inserted = try PDFEditingDocument.insertingBlank(moved, after: 2)
        XCTAssertTrue(inserted.starts(with: moved))
        let reader = try PDFReadingSnapshot(data: inserted)
        XCTAssertEqual(reader.count, 3)
        XCTAssertEqual(try reader.geometry(1).rotation, 0)
        XCTAssertEqual(try reader.geometry(2).rotation, 90)
        XCTAssertEqual(try reader.geometry(2).userBounds, CGRect(x: 8, y: 10, width: 80, height: 60))
        XCTAssertEqual(try reader.geometry(3).rotation, 90)
        XCTAssertEqual(try reader.geometry(3).userBounds, CGRect(x: 0, y: 0, width: 96, height: 80))
        XCTAssertTrue(try reader.text(3).text.isEmpty)
        XCTAssertThrowsError(try PDFEditingDocument.insertingBlank(moved, after: 0))
        let protected = fixture("", second: "", catalog: "/Perms << >>")
        XCTAssertThrowsError(try PDFEditingDocument.reordering(protected, pages: [2, 1]))
        XCTAssertThrowsError(try PDFEditingDocument.insertingBlank(protected, after: 1))
    }

    @MainActor func testResizePaperAcrossRotationsAndHistory() async throws {
        let size = CGSize(width: 200, height: 200)
        for rotation in [0, 90, 180, 270] {
            let input = fixture("0 g 0 0 96 80 re f", rotation: rotation, second: "", baseFont: "Helvetica",
                                continuation: "\n1 g BT /F 10 Tf 20 40 Td (AB) Tj ET")
            let editor = try PDFEditingDocument(data: input)
            let ink = PDFPageEdit.ink(paths: [[CGPoint(x: 10, y: 12), CGPoint(x: 32, y: 35)]], width: 2, color: .red)
            try await editor.apply([.init(page: 1, action: ink)], expected: editor.revision)
            let before = await editor.data
            let old = await editor.revision
            let original = try PDFReadingSnapshot(data: before)
            XCTAssertEqual(try original.text(1).text, "AB")
            let oldMarks = try await PDFReadingDocument(data: before).annotations(1)
            let bounds = try XCTUnwrap(oldMarks.first).bounds
            try await editor.resize(pages: [1], to: size, expected: old)
            let result = await editor.data
            XCTAssertTrue(result.starts(with: before))
            XCTAssertEqual(try PDFEditingDocument.sourcePageOrder(in: result, editionLength: input.count), [1, 2])
            let reader = try PDFReadingSnapshot(data: result)
            XCTAssertEqual(try reader.geometry(1).size, size)
            XCTAssertEqual(try reader.geometry(1).rotation, rotation)
            XCTAssertEqual(try reader.geometry(2).size, try original.geometry(2).size)
            XCTAssertEqual(try reader.text(1).text, "AB")
            let fit = CGAffineTransform(a: 2.5, b: 0, c: 0, d: 2.5,
                                        tx: rotation % 180 == 0 ? 0 : 25, ty: rotation % 180 == 0 ? 25 : 0)
            let newMarks = try await PDFReadingDocument(data: result).annotations(1)
            let moved = try XCTUnwrap(newMarks.first).bounds
            XCTAssertEqual(moved, bounds.applying(fit))
            let revision = try await ViewerRevision.load(editor)
            for backend in [PDFReferenceBackend.quartz, .mvg] {
                let image = try await revision.image(1, width: 200, backend: backend)
                let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
                let margin = rotation % 180 == 0 ? 10 * image.bytesPerRow + 400 : 100 * image.bytesPerRow + 40
                XCTAssertGreaterThan(bytes[margin], 245)
                XCTAssertLessThan(bytes[100 * image.bytesPerRow + 400], 40)
            }
            do {
                try await editor.resize(pages: [1], to: size, expected: old)
                XCTFail("stale resize")
            } catch is PDFUnsupported {}
            await editor.undo()
            let undo = await editor.data
            XCTAssertEqual(undo, before)
            await editor.redo()
            let redo = await editor.data
            XCTAssertEqual(redo, result)
            let batch = try PDFEditingDocument.resizing(result, pages: [1, 2], to: CGSize(width: 240, height: 320))
            let check = try PDFReadingSnapshot(data: batch)
            for number in 1...2 { XCTAssertEqual(try check.geometry(number).size, CGSize(width: 240, height: 320)) }
        }
    }

    @MainActor func testResizedDestinationsFromOtherPagesAndOutline() async throws {
        let data = fixture("", rotation: 90, annotation: """
            /Annots [<< /Subtype /Link /Rect [20 25 40 45] /Dest [3 0 R /XYZ 20 40 null] >>]
            """, second: "", secondAnnotation: """
            /Annots [
            << /Subtype /Link /Rect [1 1 12 12] /Dest [3 0 R /XYZ 20 40 2] >>
            << /Subtype /Link /Rect [1 15 12 25] /Dest /local >>
            << /Subtype /Link /Rect [1 26 12 36] /A << /S /GoTo /D (detail) >> >>
            << /Subtype /Link /Rect [1 37 12 47] /Dest [3 0 R /XYZ null 30 null] >>
            << /Subtype /Link /Rect [1 48 12 58] /Dest [10 0 R /XYZ 4 5 null] >>
            16 0 R ]
            """, catalog: """
            /OpenAction [3 0 R /XYZ 20 40 2]
            /Dests << /local << /D [3 0 R /FitR 18 20 38 40] >> >>
            /Names << /Dests << /Kids [12 0 R] >> >>
            /Outlines 13 0 R
            """, extraObjects: [
                "<< /Names [(detail) [3 0 R /FitH 40]] /Limits [(detail) (detail)] >>",
                "<< /Type /Outlines /First 14 0 R /Last 15 0 R /Count 2 >>",
                "<< /Title (First) /Parent 13 0 R /Next 15 0 R /A << /S /GoTo /D [3 0 R /XYZ 20 40 null] >> >>",
                "<< /Title (Last) /Parent 13 0 R /Prev 14 0 R /Dest (detail) >>",
                "<< /Subtype /Link /Rect [10 60 20 72] /Dest [3 0 R /FitBV 28] >>"
            ])
        let editor = try PDFEditingDocument(data: data)
        try await editor.resize(pages: [1], to: CGSize(width: 200, height: 240), expected: editor.revision)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try await editor.save(to: url, expected: editor.revision)
        let bytes = try Data(contentsOf: url)
        XCTAssertTrue(bytes.starts(with: data))
        let reader = try PDFReadingDocument(data: bytes)
        let first = try await reader.annotations(1)
        let links = try await reader.annotations(2)
        let toc = try await reader.outline()
        XCTAssertEqual(links.count, 6)
        XCTAssertEqual(first.first?.destinationPoint, CGPoint(x: 36, y: 100))
        XCTAssertEqual(links.map(\.link), [.page(1), .page(1), .page(1), .page(1), .page(2), .page(1)])
        XCTAssertEqual(links.map(\.destinationPoint), [CGPoint(x: 36, y: 100), CGPoint(x: 60, y: 70),
            CGPoint(x: 0, y: 100), CGPoint(x: 0, y: 70), CGPoint(x: 4, y: 5), CGPoint(x: 60, y: 0)])
        XCTAssertEqual(toc.map(\.destinationPoint), [CGPoint(x: 36, y: 100), CGPoint(x: 0, y: 100)])
        let tail = String(decoding: bytes.dropFirst(data.count), as: UTF8.self)
        XCTAssertTrue(tail.contains("/OpenAction [3 0 R /XYZ 36.000000 100.000000 2 "))
        XCTAssertTrue(tail.contains("/XYZ null 70.000000 null "))
        let model = ViewerModel()
        model.navigate(to: 1, point: toc.first?.destinationPoint)
        XCTAssertEqual(model.jumpPoint, CGPoint(x: 36, y: 100))
        model.jump = 1
        XCTAssertNil(model.jumpPoint)
        await editor.undo()
        let original = await editor.data
        XCTAssertEqual(original, data)
    }

    func testResizeRejectsCyclicDestinationTrees() throws {
        let size = CGSize(width: 300, height: 400)
        let tree = fixture("", catalog: "/Names << /Dests 10 0 R >>", extraObjects: ["<< /Kids [10 0 R] >>"])
        XCTAssertThrowsError(try PDFEditingDocument.resizing(tree, pages: [1], to: size))
        let heading = fixture("", catalog: "/Outlines << /First 10 0 R >>",
                              extraObjects: ["<< /Title (Loop) /Dest [3 0 R /FitH 30] /Next 10 0 R >>"])
        XCTAssertThrowsError(try PDFEditingDocument.resizing(heading, pages: [1], to: size))
    }

    @MainActor func testRejectInvalidResizeWithoutPublishing() async throws {
        let input = fixture("", annotation: "/Annots [12 0 R]", second: "", secondAnnotation: "/Annots [12 0 R]",
                            extraObjects: ["<< /Type /Annot /Subtype /Square /Rect [10 10 20 20] >>"])
        let editor = try PDFEditingDocument(data: input)
        let old = await editor.revision
        for pages in [[], [0], [3], [1, 1], [1], [2], [1, 2]] {
            do {
                try await editor.resize(pages: pages, to: CGSize(width: 120, height: 160), expected: old)
                XCTFail("invalid resize")
            } catch is PDFUnsupported {}
        }
        for width in [CGFloat.nan, .infinity, 0, -1, 14_401] {
            XCTAssertThrowsError(try PDFEditingDocument.resizing(fixture(""), pages: [1],
                                                                  to: CGSize(width: width, height: 100)))
        }
        let after = await editor.data
        let revision = await editor.revision
        XCTAssertEqual(after, input)
        XCTAssertEqual(revision, old)
    }

    @MainActor func testPageOrganization() async throws {
        let data = fixture("0 g 10 10 6 6 re f", rotation:90, second:"")
        let editor = try PDFEditingDocument(data:data)
        func sizes() async throws -> [CGSize] {
            let reader = try PDFReadingDocument(data:await editor.data)
            var result = [CGSize]()
            for n in 1...reader.count { result.append(try await reader.geometry(n).size) }
            return result
        }
        let a = CGSize(width:60,height:80), b = CGSize(width:96,height:80)
        try await editor.organize(.moveLater,page:1,expected:editor.revision)
        let moved = try await sizes()
        XCTAssertEqual(moved,[b,a])
        try await editor.organize(.duplicate,page:2,expected:editor.revision)
        try await editor.organize(.insertBlank,page:1,expected:editor.revision)
        let inserted = try await sizes()
        XCTAssertEqual(inserted,[b,b,a,a])
        let blank = try PDFMetalDocument(data:await editor.data)
        _ = try await blank.render(page:2,pixels:b)
        try await editor.organize(.delete,page:1,expected:editor.revision)
        let deleted = try await sizes()
        XCTAssertEqual(deleted,[b,a,a])
        await editor.undo()
        let undone = try await sizes()
        XCTAssertEqual(undone,inserted)
        await editor.redo()
        let redone = try await sizes()
        XCTAssertEqual(redone,deleted)
        let nested = try PDFEditingDocument(data:fixture("", second:"", branches:true))
        try await nested.organize(.moveEarlier,page:2,expected:nested.revision)
        try await nested.organize(.insertBlank,page:2,expected:nested.revision)
        let checked = try PDFReadingDocument(data:await nested.data)
        let first = try await checked.geometry(1).size
        let last = try await checked.geometry(3).size
        XCTAssertEqual(first,b)
        XCTAssertEqual(last,a)
        let protected = fixture("",annotation:"/Annots [<< /Subtype /Link /Dest [10 0 R /Fit] >>]",second:"")
        let linked = try PDFEditingDocument(data:protected)
        do {
            try await linked.organize(.delete,page:2,expected:linked.revision)
            XCTFail("dangling link")
        } catch {}
        let unchanged = await linked.data
        XCTAssertEqual(unchanged,protected)
        let removable = fixture("",annotation:"/Annots [<< /Subtype /Link /Dest [3 0 R /Fit] /Rect [10 10 20 20] >>]",
            second:"",catalog:"/Outlines << /First << /Title (First) /Dest [3 0 R /Fit] >> >>")
        let other = try PDFEditingDocument(data:removable)
        do { try await other.organize(.delete,page:1,expected:other.revision); XCTFail("outline target") } catch {}
        try await other.organize(.delete,page:2,expected:other.revision)
        let kept = try PDFReadingDocument(data:await other.data)
        let entries = try await kept.outline()
        let links = try await kept.annotations(1)
        XCTAssertEqual(entries.first?.link,.page(1))
        XCTAssertEqual(links.first?.link,.page(1))
    }

    @MainActor func testLegacyPlaceholderDoesNotShadowFitDestination() async throws {
        let link = "<< /Type /Annot /Subtype /Link /Rect [20 45 60 65] /Dest [10 0 R /Fit] /A << /S /GoTo /D [/#23232 /Fit] >> >>"
        let bytes = fixture("", annotation: "/Annots [12 0 R]", second: "", extraObjects: [link])
        let reordered = try PDFEditingDocument.reordering(bytes, pages: [2, 1])
        let links = try await PDFReadingDocument(data: reordered).annotations(2)
        XCTAssertEqual(links.first?.link, .page(1))
        let tail = String(decoding: reordered.dropFirst(bytes.count), as: UTF8.self)
        XCTAssertTrue(tail.contains("/D [10 0 R /Fit]"))
        XCTAssertFalse(tail.contains("/Dest "))
    }

    #if os(macOS)
    @MainActor func testSwiftPageRotation() async throws {
        let stream = "1 0 0 rg 12 15 9 12 re f BT /G 8 Tf 18 42 Td (ABC) Tj ET"
        let input = fixture(stream, rotation: 90, second: stream, baseFont: "Helvetica")
        let doc = try XCTUnwrap(PDFDocument(data: input))
        let first = try XCTUnwrap(doc.page(at: 0)), second = try XCTUnwrap(doc.page(at: 1))
        let selection = try XCTUnwrap(doc.findString("ABC").first)
        let initial = selection.bounds(for: first)
        XCTAssertThrowsError(try first.setRotation(45))
        first.rotation = Int.max
        XCTAssertEqual(first.rotation, 90)
        for (angle, expected) in [(-90, 270), (360, 0), (180, 180), (450, 90)] {
            first.rotation = angle
            XCTAssertTrue(first === doc.page(at: 0))
            XCTAssertTrue(second === doc.page(at: 1))
            XCTAssertEqual(first.rotation, expected)
            XCTAssertEqual(Int(try XCTUnwrap(first.pageRef).rotationAngle), expected)
            XCTAssertEqual(Int(try XCTUnwrap(doc.documentRef?.page(at: 1)).rotationAngle), expected)
            XCTAssertEqual(second.rotation, 0)
            XCTAssertEqual(selection.string, "ABC")
            let reference = try XCTUnwrap(PDFDocument(data: fixture(stream, rotation: expected, baseFont: "Helvetica")))
            let control = try XCTUnwrap(reference.findString("ABC").first)
            let rect = selection.bounds(for: first)
            XCTAssertEqual(rect, control.bounds(for: try XCTUnwrap(reference.page(at: 0))))
            // Inverting the page transform can change the final floating point bit.
            XCTAssertEqual(rect.integral, initial.integral)
            XCTAssertEqual(try first.reader.geometry(1).rotation, expected)
        }
        XCTAssertEqual(try doc.serialized(), input)
        let widget = PDFAnnotation(bounds: CGRect(x: 15, y: 16, width: 60, height: 16), forType: .widget, withProperties: nil)
        widget.fieldName = "Name"
        widget.widgetStringValue = "Amy"
        first.addAnnotation(widget)
        first.rotation = 180
        second.rotation = -90
        let saved = try XCTUnwrap(PDFDocument(data: doc.serialized()))
        let page = try XCTUnwrap(saved.page(at: 0))
        let field = try XCTUnwrap(page.annotations.first)
        XCTAssertEqual(field.widgetStringValue, "Amy")
        field.widgetStringValue = "Bob"
        page.rotation = 0
        let mark = PDFAnnotation(bounds: CGRect(x: 15, y: 37, width: 23, height: 12), forType: .square, withProperties: nil)
        mark.contents = "Rotated"
        page.addAnnotation(mark)
        field.widgetStringValue = "Eve"
        page.rotation = 90
        XCTAssertTrue(page.annotations.first === field)
        XCTAssertEqual(field.widgetStringValue, "Eve")
        let encoded = try saved.serialized()
        let reopened = try XCTUnwrap(PDFDocument(data: encoded))
        let final = try XCTUnwrap(reopened.page(at: 0))
        XCTAssertEqual(final.rotation, 90)
        XCTAssertEqual(reopened.page(at: 1)?.rotation, 270)
        XCTAssertEqual(final.annotations.first?.widgetStringValue, "Eve")
        XCTAssertEqual(final.annotations.last?.contents, "Rotated")
        XCTAssertEqual(final.annotations.last?.bounds, mark.bounds)
        let image = try await PDFMetalDocument(data: encoded).pageImage(page: 1, width: 180)
        XCTAssertEqual(image.height, 240)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try encoded.write(to: URL(fileURLWithPath: dir).appendingPathComponent("rotated-fields.pdf"))
        }
    }

    @MainActor func testPopupLifecycleAndReplyPreservation() async throws {
        let source = fixture("", rotation: 90, annotation: "/Annots [10 0 R 11 0 R]", extraObjects: [
            "<< /Subtype /Text /Rect [10 12 25 27] /Contents (Root) >>",
            "<< /Subtype /Text /Rect [35 15 50 30] /IRT 10 0 R /Contents (Reply) >>"
        ])
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let page = try XCTUnwrap(doc.page(at: 0))
        let root = try XCTUnwrap(page.annotations.first)
        let frame = CGRect(x: 40, y: 38, width: 35, height: 24)
        let panel = PDFAnnotation(bounds: frame, forType: .popup, withProperties: nil)
        panel.isOpen = true
        root.popup = panel
        XCTAssertTrue(panel.page === page)
        XCTAssertTrue(page.annotations.last === panel)
        XCTAssertNil(page.annotation(at: CGPoint(x: 55, y: 45)))
        page.annotations[1].popup = panel
        XCTAssertNil(page.annotations[1].popup)
        let data = try doc.serialized()
        let entries = try await PDFReadingDocument(data: data).annotations(1)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first?.popupIsOpen, true)
        XCTAssertEqual(entries.last?.replyTo, entries.first?.id)
        let reopened = try XCTUnwrap(PDFDocument(data: data))
        let next = try XCTUnwrap(reopened.page(at: 0))
        let child = try XCTUnwrap(next.annotations.first?.popup)
        XCTAssertEqual(child.bounds, frame)
        XCTAssertTrue(child === next.annotations.last)
        child.bounds = .zero
        XCTAssertThrowsError(try reopened.serialized())
        next.removeAnnotation(child)
        XCTAssertNil(next.annotations.first?.popup)
        XCTAssertNil(child.page)
        let detached = try reopened.serialized()
        let remaining = try await PDFReadingDocument(data: detached).annotations(1)
        XCTAssertNil(remaining.first?.popupBounds)
        XCTAssertEqual(remaining.last?.replyTo, remaining.first?.id)
        XCTAssertEqual(remaining.map(\.contents), ["Root", "Reply"])
        let copy = try XCTUnwrap(PDFDocument(data: data))
        let original = try XCTUnwrap(copy.page(at: 0))
        original.removeAnnotation(try XCTUnwrap(original.annotations.first))
        XCTAssertEqual(original.annotations.count, 1)
        let result = try await PDFReadingDocument(data: copy.serialized()).annotations(1)
        XCTAssertEqual(result.map(\.contents), ["Reply"])
        XCTAssertNil(result.first?.replyTo)
    }

    @MainActor func testSwiftNamedStampRoundTrip() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let source = fixture("", rotation: 90)
        let document = try XCTUnwrap(PDFDocument(data: source))
        let stamp = PDFAnnotation(bounds: CGRect(x: 16, y: 28, width: 60, height: 20), forType: .stamp,
                                  withProperties: [PDFAnnotationKey.iconName: "Draft"])
        stamp.contents = "Independent comment"
        stamp.color = .blue
        try XCTUnwrap(document.page(at: 0)).addAnnotation(stamp)
        let initial = try document.serialized()
        let reopened = try XCTUnwrap(PDFDocument(data: initial))
        let mark = try XCTUnwrap(reopened.page(at: 0)?.annotations.first)
        XCTAssertEqual(mark.stampName, "/Draft")
        XCTAssertEqual(mark.bounds, stamp.bounds)
        let before = try await pixels(initial)
        let blank = try await pixels(source)
        XCTAssertNotEqual(before, blank)
        mark.stampName = "A/B #1"
        let saved = try reopened.serialized()
        let after = try await pixels(saved)
        XCTAssertNotEqual(after, before)
        let final = try XCTUnwrap(PDFDocument(data: saved))
        let renamed = try XCTUnwrap(final.page(at: 0)?.annotations.first)
        XCTAssertEqual(renamed.stampName, "/A/B #1")
        XCTAssertEqual(renamed.contents, stamp.contents)
        renamed.stampName = "invalid\nname"
        XCTAssertThrowsError(try final.serialized())
        renamed.stampName = String(repeating: "x", count: 128)
        XCTAssertThrowsError(try final.serialized())

        let imported = fixture("", form: "1 0 0 rg 0 0 10 10 re f", annotation: "/Annots [10 0 R]",
            extraObjects: ["<< /Type /Annot /Subtype /Stamp /Name (Imported) /Rect [20 30 70 50] /AP << /N 5 0 R >> >>"])
        let other = try XCTUnwrap(PDFDocument(data: imported))
        let custom = try XCTUnwrap(other.page(at: 0)?.annotations.first)
        XCTAssertEqual(custom.stampName, "Imported")
        custom.stampName = "/Approved"
        let modified = try other.serialized()
        let originalPixels = try await pixels(imported)
        let modifiedPixels = try await pixels(modified)
        XCTAssertEqual(originalPixels, modifiedPixels)
        XCTAssertEqual(PDFDocument(data: modified)?.page(at: 0)?.annotations.first?.stampName, "/Approved")
    }

    @MainActor func testSwiftInkMutablePathsAndRotation() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 180,
                size: CGSize(width: 180, height: 240), annotations: .screen)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let source = fixture("", rotation: 90)
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let page = try XCTUnwrap(doc.page(at: 0))
        let mark = PDFAnnotation(bounds: CGRect(x: 16, y: 18, width: 54, height: 38), forType: .ink, withProperties: nil)
        XCTAssertNil(mark.paths)
        let first = PDFAnnotationPath()
        first.move(to: CGPoint(x: 3, y: 4))
        first.line(to: CGPoint(x: 15, y: 12))
        let second = PDFAnnotationPath()
        second.move(to: CGPoint(x: 6, y: 17))
        second.curve(to: CGPoint(x: 45, y: 17), controlPoint1: CGPoint(x: 10, y: 36), controlPoint2: CGPoint(x: 38, y: 36))
        mark.add(first)
        mark.add(second)
        XCTAssertTrue(mark.paths?.first === first)
        mark.contents = "笔迹"
        mark.color = .blue
        page.addAnnotation(mark)
        let saved = try doc.serialized()
        let blank = try await pixels(source), original = try await pixels(saved)
        XCTAssertNotEqual(original, blank)
        let reopened = try XCTUnwrap(PDFDocument(data: saved))
        let ink = try XCTUnwrap(reopened.page(at: 0)?.annotations.first)
        XCTAssertEqual(ink.paths?.count, 2)
        XCTAssertEqual(ink.paths?.first?.bounds, first.bounds)
        XCTAssertGreaterThan(try XCTUnwrap(ink.paths?.last).elementCount, 4)
        XCTAssertEqual(try reopened.serialized(), saved)
        let path = try XCTUnwrap(ink.paths?.first)
        path.line(to: CGPoint(x: 36, y: 9))
        let changed = try reopened.serialized()
        let extended = try await pixels(changed)
        XCTAssertNotEqual(extended, original)
        XCTAssertEqual(PDFDocument(data: changed)?.page(at: 0)?.annotations.first?.paths?.first?.currentPoint,
                       CGPoint(x: 36, y: 9))
        ink.remove(try XCTUnwrap(ink.paths?.last))
        ink.color = .red
        ink.bounds.origin = CGPoint(x: 22, y: 24)
        ink.contents = "一笔"
        let final = try reopened.serialized()
        let edited = try XCTUnwrap(PDFDocument(data: final))
        let remaining = try XCTUnwrap(edited.page(at: 0)?.annotations.first)
        XCTAssertEqual(remaining.paths?.count, 1)
        XCTAssertEqual(remaining.paths?.first?.bounds, path.bounds)
        XCTAssertEqual(remaining.bounds, ink.bounds)
        XCTAssertEqual(remaining.contents, "一笔")
        let last = try await pixels(final)
        XCTAssertNotEqual(last, extended)
        edited.page(at: 0)?.removeAnnotation(remaining)
        let removed = try await pixels(edited.serialized())
        XCTAssertEqual(removed, blank)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try final.write(to: URL(fileURLWithPath: dir).appendingPathComponent("swift-ink.pdf"))
        }
    }

    private func annotationLayers(_ entries: String) -> Data {
        fixture("", form: "0 0 10 10 re f", annotation: "/Annots [\(entries)]",
                catalog: "/OCProperties << /OCGs [10 0 R 11 0 R] /D << /OFF [11 0 R] >> >>",
                extraObjects: [
                    "<< /Type /OCG /Name (Shown) >>", "<< /Type /OCG /Name (Hidden) >>",
                    "<< /Type /OCMD /OCGs [10 0 R 11 0 R] /P /AllOn >>",
                    "<< /Type /OCMD /VE [/And 10 0 R [/Not 11 0 R]] >>"
                ])
    }

    @MainActor func testLayerIntentAnnotationRoundTrip() async throws {
        let source = fixture("", annotation: """
            /Annots [<< /Subtype /Square /Rect [14 20 38 44] /C [1 0 0] /IC [0 1 0] /F 4 /OC 10 0 R >>
                     << /Subtype /Circle /Rect [45 20 75 45] /IC [0 0 1] /F 4 /OC 11 0 R >>]
            """, catalog: "/OCProperties << /OCGs [10 0 R 11 0 R] /D << /Intent /Design /BaseState /OFF >> >>",
            extraObjects: ["<< /Type /OCG /Name (Visible) /Intent [/View] >>",
                           "<< /Type /OCG /Name (Hidden) /Intent [/View /Design] >>"])
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let square = try XCTUnwrap(doc.page(at: 0)?.annotation(at: CGPoint(x: 22, y: 28)))
        square.contents = "Reviewed"
        square.bounds.origin.x += 2
        let saved = try doc.serialized()
        let reopened = try XCTUnwrap(PDFDocument(data: saved)?.page(at: 0))
        XCTAssertEqual(reopened.annotations.count, 2)
        XCTAssertEqual(reopened.annotation(at: CGPoint(x: 22, y: 28))?.contents, "Reviewed")
        XCTAssertNil(reopened.annotation(at: CGPoint(x: 60, y: 32)))
        let revision = try await ViewerRevision.load(PDFEditingDocument(data: saved))
        let items = try await revision.reader.annotations(1)
        XCTAssertEqual(items.map(\.kind), ["Square"])
        for mode in [AnnotationMode.screen, .print] {
            let image = try await revision.image(1, width: 320, annotations: mode)
            let data = try XCTUnwrap(image.dataProvider?.data) as Data
            let row = (70 - 32) * 4 * image.bytesPerRow
            XCTAssertEqual(data[row + (22 - 8) * 16], 0)
            XCTAssertEqual(data[row + (60 - 8) * 16 + 2], 255)
        }
    }

    @MainActor func testConcurrentAnnotationPatchesAtHighZoom() async throws {
        let source = fixture("", annotation: "/Annots [<< /Subtype /Square /Rect [9 11 87 69] /IC [1 0 0] /F 4 >>]")
        let renderer = try PDFMetalDocument(viewerData: source, password: nil)
        let size = CGSize(width: 80, height: 60)
        for width: CGFloat in [2048, 1536, 2048] {
            let body = try await renderer.displayFrame(page: 1, width: width, size: size, displayScale: 2)
            let layer = try await renderer.annotationLayer(page: 1, width: width, size: size, displayScale: 2,
                                                           previous: nil, changedSlots: [])
            XCTAssertGreaterThan(layer.patches.count, 3)
            let tasks = ([body] + layer.patches.map(\.frame)).map { frame in
                Task { @MainActor in
                    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                        width: Int(frame.pixels.width), height: Int(frame.pixels.height), mipmapped: false)
                    descriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
                    descriptor.storageMode = .shared
                    let target = try XCTUnwrap(frame.device.makeTexture(descriptor: descriptor))
                    try await frame.draw(into: target)
                    var sample = [UInt8](repeating: 0, count: 4)
                    target.getBytes(&sample, bytesPerRow: 4,
                                    from: MTLRegionMake2D(target.width / 2, target.height / 2, 1, 1), mipmapLevel: 0)
                    return sample
                }
            }
            for (index, task) in tasks.enumerated() {
                let pixel = try await task.value
                XCTAssertEqual(pixel, index == 0 ? [255, 255, 255, 255] : [0, 0, 255, 255])
            }
        }
    }

    @MainActor func testLayeredAnnotationScreenAndPrint() async throws {
        let square = "/Subtype /Square /Rect [14 20 38 44] /C [1 0 0] /IC [0 1 0] /F 4"
        let stamp = "/Subtype /Stamp /Rect [45 20 63 45] /AP << /N 5 0 R >> /F 36"
        let source = annotationLayers("""
            << \(square) /OC 13 0 R >>
            << \(stamp) /OC 10 0 R >>
            << /Subtype /Circle /Rect [20 30 75 55] /IC [0 0 1] /F 4 /OC 11 0 R >>
            << /Subtype /Stamp /Rect [50 12 78 40] /AP << /N 5 0 R >> /F 4 /OC 12 0 R >>
            """)
        let reference = fixture("", form: "0 0 10 10 re f", annotation: "/Annots [<< \(square) >> << \(stamp) >>]")
        let actual = try await ViewerRevision.load(PDFEditingDocument(data: source))
        let expected = try await ViewerRevision.load(PDFEditingDocument(data: reference))
        func pixels(_ image: CGImage) throws -> Data { try XCTUnwrap(image.dataProvider?.data) as Data }
        for backend in [PDFReferenceBackend.quartz, .mvg] {
            let screen = try await actual.image(1, width: 240, backend: backend)
            let printed = try await actual.image(1, width: 240, annotations: .print, backend: backend)
            let plain = try await actual.image(1, width: 240, annotations: .omitted, backend: backend)
            let referenceScreen = try await expected.image(1, width: 240, backend: backend)
            let referencePrint = try await expected.image(1, width: 240, annotations: .print, backend: backend)
            XCTAssertEqual(try pixels(screen), try pixels(referenceScreen))
            XCTAssertEqual(try pixels(printed), try pixels(referencePrint))
            XCTAssertNotEqual(try pixels(screen), try pixels(plain))
            XCTAssertNotEqual(try pixels(screen), try pixels(printed))
        }
        let flattened = try vectorPrintSource(source)
        let output = try program(flattened)
        XCTAssertEqual(output.commands.filter { if case .path = $0 { return true }; return false }.count,
                       try program(vectorPrintSource(reference)).commands.filter { if case .path = $0 { return true }; return false }.count)
    }

    @MainActor func testLayeredAnnotationHitTestingAndRoundTrip() async throws {
        let source = annotationLayers("""
            << /Subtype /Square /Rect [14 20 38 44] /C [1 0 0] /F 4 /OC 10 0 R >>
            << /Subtype /Link /Rect [14 20 38 44] /Border [0 0 0] /OC 12 0 R /Dest [3 0 R /Fit] >>
            << /Subtype /Widget /FT /Tx /T (Private) /V (Hidden) /Rect [45 20 80 44] /OC 11 0 R >>
            << /Subtype /Link /Rect [14 50 38 60] /Border [0 0 0] /OC 13 0 R /Dest [3 0 R /Fit] >>
            """)
        func check(_ data: Data) async throws -> PDFDocument {
            let doc = try XCTUnwrap(PDFDocument(data: data))
            let page = try XCTUnwrap(doc.page(at: 0))
            XCTAssertEqual(page.annotations.count, 4)
            XCTAssertTrue(page.annotations.allSatisfy(\.shouldDisplay))
            XCTAssertEqual(page.annotation(at: CGPoint(x: 16, y: 30))?.type, "Square")
            XCTAssertNil(page.annotation(at: CGPoint(x: 56, y: 30)))
            XCTAssertEqual(page.annotation(at: CGPoint(x: 16, y: 55))?.type, "Link")
            let items = try await PDFReadingDocument(data: data).annotations(1)
            XCTAssertEqual(items.map(\.id), [0, 3])
            XCTAssertEqual(items.map(\.kind), ["Square", "Link"])
            XCTAssertNotNil(items.last?.link)
            return doc
        }
        let doc = try await check(source)
        let square = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
        square.bounds.origin.x += 1
        square.contents = "Checked"
        let saved = try doc.serialized()
        let reopened = try await check(saved)
        XCTAssertEqual(reopened.page(at: 0)?.annotations.first?.contents, "Checked")
        XCTAssertEqual(reopened.page(at: 0)?.annotations.first?.bounds, square.bounds)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("annotation-layers.pdf"))
        }
    }

    @MainActor func testUnknownAnnotationLayerDoesNotBecomeInteractive() async throws {
        let source = annotationLayers("""
            << /Subtype /Link /Rect [14 20 38 44] /OC << /Type /OCG /Name (Shown) >> /Dest [3 0 R /Fit] >>
            """)
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let page = try XCTUnwrap(doc.page(at: 0))
        XCTAssertEqual(page.annotations.count, 1)
        XCTAssertNil(page.annotation(at: CGPoint(x: 16, y: 30)))
        XCTAssertThrowsError(try program(source))
        do {
            _ = try await PDFReadingDocument(data: source).annotations(1)
            XCTFail("unknown layer exposed a link")
        } catch is PDFUnsupported {}
    }

    @MainActor func testSwiftVisibilityScreenAndPrint() async throws {
        let size = CGSize(width: 80, height: 60)
        func pixels(_ image: CGImage) throws -> Data { try XCTUnwrap(image.dataProvider?.data) as Data }
        for flags in [0, 4, 32, 36] {
            let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
            let page = try XCTUnwrap(doc.page(at: 0))
            let mark = PDFAnnotation(bounds: CGRect(x: 18, y: 20, width: 50, height: 30), forType: .square,
                                     withProperties: [PDFAnnotationKey.flags: flags])
            mark.interiorColor = .blue
            page.addAnnotation(mark)
            let point = CGPoint(x: 30, y: 30)
            XCTAssertEqual(page.annotation(at: point) === mark, flags & 32 == 0)
            let data = try doc.serialized()
            let saved = try XCTUnwrap(PDFDocument(data: data))
            let item = try XCTUnwrap(saved.page(at: 0)?.annotations.first)
            XCTAssertEqual(item.shouldDisplay, flags & 32 == 0)
            XCTAssertEqual(item.shouldPrint, flags & 4 != 0)
            let annotations = try await PDFReadingDocument(data: data).annotations(1)
            XCTAssertEqual(annotations.isEmpty, !item.shouldDisplay)
            let renderer = try PDFMetalDocument(data: data)
            let plain = try await renderer.pageImage(page: 1, width: 160, size: size, annotations: .omitted)
            let screen = try await renderer.pageImage(page: 1, width: 160, size: size, annotations: .screen)
            let printed = try await renderer.pageImage(page: 1, width: 160, size: size, annotations: .print)
            XCTAssertEqual(try pixels(screen) != pixels(plain), item.shouldDisplay)
            XCTAssertEqual(try pixels(printed) != pixels(plain), item.shouldPrint)
        }
    }

    @MainActor func testSwiftVisibilityPreservesFlagsAndLocks() throws {
        let source = fixture("", annotation: """
            /Annots [<< /Subtype /Square /Rect [14 18 75 55] /F 28 >>
                     << /Subtype /Text /Rect [12 20 22 30] >>
                     << /Subtype /Circle /Rect [13 21 30 40] /F 128 >>]
            """)
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let marks = try XCTUnwrap(doc.page(at: 0)?.annotations)
        XCTAssertEqual(marks.count, 3)
        guard marks.count == 3 else { return }
        XCTAssertTrue(marks[1].shouldDisplay)
        XCTAssertFalse(marks[1].shouldPrint)
        marks[0].shouldDisplay = false
        marks[0].shouldPrint = false
        marks[1].shouldPrint = true
        let saved = try XCTUnwrap(PDFDocument(data: doc.serialized()))
        let page = try XCTUnwrap(saved.page(at: 0))
        let entries = try XCTUnwrap(PDFCoreTests.list(XCTUnwrap(page.oraclePage?.dictionary), "Annots"))
        for (index, expected) in [56, 4, 128].enumerated() {
            var raw: CGPDFDictionaryRef?
            XCTAssertTrue(CGPDFArrayGetDictionary(entries, index, &raw))
            XCTAssertEqual(try integer(XCTUnwrap(raw), "F"), expected)
        }
        let hidden = try XCTUnwrap(page.annotations.first)
        hidden.shouldPrint = true
        hidden.bounds.origin.x += 1
        XCTAssertThrowsError(try saved.serialized())
        hidden.bounds.origin.x -= 1
        XCTAssertNoThrow(try saved.serialized())
        marks[2].shouldPrint = true
        XCTAssertThrowsError(try doc.serialized())
    }

    @MainActor func testSwiftVisibilitySharedLinkIsPageLocal() throws {
        let list = "/Annots [12 0 R]"
        let source = fixture("", annotation: list, second: "", secondAnnotation: list, extraObjects: [
            "<< /Subtype /Link /Rect [15 15 65 25] /F 32 /A << /S /URI /URI (https://example.org/) >> >>"
        ])
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let link = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
        link.shouldPrint = true
        let saved = try XCTUnwrap(PDFDocument(data: doc.serialized()))
        for index in 0...1 {
            let item = try XCTUnwrap(saved.page(at: index)?.annotations.first)
            XCTAssertFalse(item.shouldDisplay)
            XCTAssertEqual(item.shouldPrint, index == 0)
            XCTAssertEqual(item.url?.absoluteString, "https://example.org/")
        }
    }

    @MainActor func testSwiftVisibilityWidgetAndLink() throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
        let page = try XCTUnwrap(doc.page(at: 0))
        let widget = PDFAnnotation(bounds: CGRect(x: 15, y: 40, width: 60, height: 20), forType: .widget, withProperties: nil)
        widget.fieldName = "Name"
        widget.widgetStringValue = "Amy"
        let link = PDFAnnotation(bounds: CGRect(x: 15, y: 15, width: 50, height: 10), forType: .link, withProperties: nil)
        link.url = URL(string: "https://example.org/")
        for item in [widget, link] {
            item.shouldDisplay = false
            item.shouldPrint = false
            page.addAnnotation(item)
        }
        let saved = try XCTUnwrap(PDFDocument(data: doc.serialized()))
        let items = try XCTUnwrap(saved.page(at: 0)?.annotations)
        XCTAssertEqual(items.count, 2)
        for item in items {
            XCTAssertFalse(item.shouldDisplay)
            XCTAssertFalse(item.shouldPrint)
            item.shouldDisplay = true
            item.shouldPrint = true
        }
        let result = try XCTUnwrap(PDFDocument(data: saved.serialized()))
        let final = try XCTUnwrap(result.page(at: 0)?.annotations)
        XCTAssertTrue(final.allSatisfy { $0.shouldDisplay && $0.shouldPrint })
        XCTAssertEqual(final.first { $0.type == "Widget" }?.widgetStringValue, "Amy")
        XCTAssertEqual(final.first { $0.type == "Link" }?.url, link.url)
    }

    @MainActor func testSwiftReviewMetadataRoundTrip() throws {
        let date = Date(timeIntervalSince1970: 1700000000)
        let original = try XCTUnwrap(PDFDocument(data: fixture("")))
        let line = PDFAnnotation(bounds: CGRect(x: 14, y: 20, width: 60, height: 30), forType: .line,
                                 withProperties: [PDFAnnotationKey.textLabel: "审校", PDFAnnotationKey.date: date])
        original.page(at: 0)?.addAnnotation(line)
        let first = try original.serialized()
        let saved = try XCTUnwrap(PDFDocument(data: first))
        let mark = try XCTUnwrap(saved.page(at: 0)?.annotations.first)
        XCTAssertEqual(mark.userName, "审校")
        XCTAssertEqual(mark.modificationDate, date)
        XCTAssertEqual(try saved.serialized(), first)
        mark.userName = "复核"
        mark.modificationDate = date.addingTimeInterval(3600)
        mark.bounds.origin.x += 3
        mark.contents = "备注"
        let moved = try XCTUnwrap(PDFDocument(data: saved.serialized()))
        let item = try XCTUnwrap(moved.page(at: 0)?.annotations.first)
        XCTAssertEqual(item.bounds, mark.bounds)
        XCTAssertEqual(item.userName, "复核")
        XCTAssertEqual(item.contents, "备注")
        XCTAssertEqual(item.modificationDate, mark.modificationDate)
        item.userName = nil
        item.modificationDate = nil
        item.endLineStyle = .openArrow
        let cleared = try XCTUnwrap(PDFDocument(data: moved.serialized()))
        let empty = try XCTUnwrap(cleared.page(at: 0)?.annotations.first)
        XCTAssertNil(empty.userName)
        XCTAssertNil(empty.modificationDate)
        XCTAssertEqual(empty.endLineStyle, .openArrow)
        empty.modificationDate = Date(timeIntervalSince1970: .infinity)
        XCTAssertThrowsError(try cleared.serialized())
        empty.modificationDate = nil
        empty.userName = String(repeating: "a", count: 1025)
        XCTAssertThrowsError(try cleared.serialized())
    }

    @MainActor func testReattachingImportedAnnotationRestoresSourceSlot() async throws {
        let source = fixture("", form: "0 0 10 10 re f", annotation: "/Annots [10 0 R 11 0 R 12 0 R]", extraObjects: [
            "<< /Subtype /FreeText /Rect [14 18 75 55] /AP << /N 5 0 R >> /NM (root) /Popup 12 0 R >>",
            "<< /Subtype /Text /Rect [15 20 25 30] /IRT 10 0 R /Contents (Reply) >>",
            "<< /Subtype /Popup /Rect [35 20 65 50] /Parent 10 0 R /Open true >>"
        ])
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let page = try XCTUnwrap(doc.page(at: 0))
        let root = try XCTUnwrap(page.annotations.first)
        let panel = try XCTUnwrap(root.popup)
        let reply = try XCTUnwrap(page.annotations.first { $0.contents == "Reply" })
        page.removeAnnotation(root)
        XCTAssertNil(panel.page)
        XCTAssertTrue(page.annotations.first === reply)
        page.addAnnotation(root)
        XCTAssertTrue(page.annotations.first === root)
        XCTAssertTrue(page.annotations.last === panel)
        XCTAssertTrue(panel.page === page)
        XCTAssertEqual(try doc.serialized(), source)

        page.removeAnnotation(reply)
        page.removeAnnotation(root)
        root.userName = "Reviewer"
        page.addAnnotation(reply)
        page.addAnnotation(root)
        let saved = try doc.serialized()
        let entries = try await PDFReadingDocument(data: saved).annotations(1)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.last?.replyTo, entries.first?.id)
        XCTAssertEqual(entries.first?.popupIsOpen, true)
        let reopened = try XCTUnwrap(PDFDocument(data: saved))
        let first = try XCTUnwrap(reopened.page(at: 0))
        XCTAssertEqual(first.annotations.first?.userName, "Reviewer")
        let list = try XCTUnwrap(PDFCoreTests.list(XCTUnwrap(first.oraclePage?.dictionary), "Annots"))
        var raw: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFArrayGetDictionary(list, 0, &raw))
        let fields = try XCTUnwrap(raw)
        XCTAssertEqual(PDFCoreTests.string(fields, "NM"), "root")
        let stream = try XCTUnwrap(PDFCoreTests.stream(XCTUnwrap(dict(fields, "AP")), "N"))
        XCTAssertEqual(try decoded(stream), Data("0 0 10 10 re f".utf8))
    }

    @MainActor func testReattachingImportedAnnotationAfterLinkPruningAndCopy() throws {
        let source = fixture("", annotation: "/Annots [12 0 R 13 0 R 14 0 R]", second: "", extraObjects: [
            "<< /Subtype /Link /Rect [12 20 24 30] /Dest [10 0 R /Fit] >>",
            "<< /Subtype /Text /Rect [15 20 25 30] /Contents (First) >>",
            "<< /Subtype /Text /Rect [35 20 45 30] /Contents (Second) >>"
        ])
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let page = try XCTUnwrap(doc.page(at: 0))
        let first = try XCTUnwrap(page.annotations.first { $0.contents == "First" })
        page.removeAnnotation(first)
        let snapshot = try XCTUnwrap(PDFDocument(data: doc.serialized()))
        XCTAssertEqual(snapshot.page(at: 0)?.annotations.map(\.contents), [nil, "Second"])
        let copy = try XCTUnwrap(doc.copy() as? PDFDocument)
        try doc.applyPageOrder([0])
        page.addAnnotation(first)
        first.contents = "Edited"
        let saved = try XCTUnwrap(PDFDocument(data: doc.serialized()))
        XCTAssertEqual(saved.page(at: 0)?.annotations.map(\.contents), ["Edited", "Second"])
        let separate = try XCTUnwrap(PDFDocument(data: copy.serialized()))
        XCTAssertEqual(separate.page(at: 0)?.annotations.map(\.contents), [nil, "Second"])
    }

    @MainActor func testSwiftMetadataOnlyKeepsAppearanceAndReplies() async throws {
        let source = fixture("", form: "0 0 10 10 re f", annotation: "/Annots [10 0 R 11 0 R]", extraObjects: [
            "<< /Subtype /FreeText /Rect [14 18 75 55] /AP << /N 5 0 R >> /T (Ada) /NM (first) /M (D:20231115061320+08'00') /CreationDate (D:20200101) /RC (rich) >>",
            "<< /Subtype /Text /Rect [10 12 16 18] /IRT 10 0 R /Contents (Reply) /T (Bob) >>"
        ])
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let mark = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
        XCTAssertEqual(mark.userName, "Ada")
        XCTAssertEqual(mark.modificationDate, Date(timeIntervalSince1970: 1700000000))
        mark.userName = "李明"
        mark.modificationDate = nil
        let data = try doc.serialized()
        let saved = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(saved.page(at: 0))
        XCTAssertEqual(page.annotations.map(\.userName), ["李明", "Bob"])
        let annotations = try await PDFReadingDocument(data: data).annotations(1)
        XCTAssertEqual(annotations.last?.replyTo, 0)
        let entries = try XCTUnwrap(PDFCoreTests.list(XCTUnwrap(page.oraclePage?.dictionary), "Annots"))
        var raw: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFArrayGetDictionary(entries, 0, &raw))
        let fields = try XCTUnwrap(raw)
        XCTAssertFalse(has(fields, "M"))
        XCTAssertFalse(has(fields, "Contents"))
        XCTAssertEqual(PDFCoreTests.string(fields, "RC"), "rich")
        XCTAssertEqual(PDFCoreTests.string(fields, "CreationDate"), "D:20200101")
        XCTAssertEqual(PDFCoreTests.string(fields, "NM"), "first")
        let stream = try XCTUnwrap(PDFCoreTests.stream(XCTUnwrap(dict(fields, "AP")), "N"))
        XCTAssertEqual(try decoded(stream), Data("0 0 10 10 re f".utf8))
    }

    @MainActor func testAnnotationBackReferenceDoesNotMoveSourceObjects() throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture("", second: "")))
        let first = try XCTUnwrap(doc.page(at: 0))
        let second = try XCTUnwrap(doc.page(at: 1))
        let note = PDFAnnotation(bounds: CGRect(x: 15, y: 20, width: 18, height: 18),
                                 forType: .square, withProperties: nil)
        note.type = "Text"
        note.contents = "Note"
        note.page = first
        XCTAssertTrue(note.page === first)
        XCTAssertTrue(first.annotations.isEmpty)
        first.addAnnotation(note)
        note.page = nil
        XCTAssertNil(note.page)
        XCTAssertTrue(first.annotations.first === note)
        second.addAnnotation(note)
        XCTAssertTrue(second.annotations.isEmpty)
        let data = try doc.serialized()
        let saved = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(saved.page(at: 0))
        let item = try XCTUnwrap(page.annotations.first)
        XCTAssertEqual(item.type, "Text")
        item.page = second
        item.contents = "Edited"
        let edited = try XCTUnwrap(PDFDocument(data: saved.serialized()))
        XCTAssertEqual(edited.page(at: 0)?.annotations.first?.contents, "Edited")
        item.type = "Widget"
        XCTAssertThrowsError(try saved.serialized())
        item.type = "Text"
        page.removeAnnotation(item)
        XCTAssertTrue(page.annotations.isEmpty)
        XCTAssertNil(item.page)
    }

    @MainActor func testFreeTextDefaultStyleDictionaryRoundTrip() throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
        let page = try XCTUnwrap(doc.page(at: 0))
        let key = PDFAnnotationKey(rawValue: "/DS")
        let box = CGRect(x: 12, y: 20, width: 72, height: 30)
        let text = PDFAnnotation(bounds: box, forType: .freeText, withProperties: nil)
        text.contents = "Comment"
        text.font = PDFAnnotationFont(name: "Helvetica", size: 10)
        let css = "font-family: '宋体'; font-size: 10pt"
        XCTAssertFalse(PDFAnnotation(bounds: box, forType: .text).setValue(css, forAnnotationKey: key))
        XCTAssertTrue(text.setValue(css, forAnnotationKey: key))
        XCTAssertFalse(text.setValue(String(repeating: "a", count: 4096), forAnnotationKey: key))
        XCTAssertEqual(text.annotationKeyValues["/DS"] as? String, css)
        page.addAnnotation(text)
        let bytes = try doc.serialized()
        let loaded = try XCTUnwrap(PDFDocument(data: bytes))
        let mark = try XCTUnwrap(loaded.page(at: 0)?.annotations.first)
        let identifier = try XCTUnwrap(mark.value(forAnnotationKey: .name) as? String)
        XCTAssertEqual(mark.value(forAnnotationKey: key) as? String, css)
        XCTAssertTrue(mark.setValue(css, forAnnotationKey: key))
        XCTAssertEqual(try loaded.serialized(), bytes)
        let next = "font-size: 11pt"
        XCTAssertTrue(mark.setValue(next, forAnnotationKey: key))
        let metadata = try loaded.serialized()
        XCTAssertFalse(String(decoding: metadata.dropFirst(bytes.count), as: UTF8.self).contains("stream\n"))
        let changed = try XCTUnwrap(PDFDocument(data: metadata))
        let edited = try XCTUnwrap(changed.page(at: 0)?.annotations.first)
        XCTAssertEqual(edited.value(forAnnotationKey: key) as? String, next)
        edited.contents = "Edited"
        let redrawn = try XCTUnwrap(PDFDocument(data: changed.serialized()))
        let restored = try XCTUnwrap(redrawn.page(at: 0)?.annotations.first)
        XCTAssertEqual(restored.value(forAnnotationKey: .name) as? String, identifier)
        XCTAssertEqual(restored.value(forAnnotationKey: key) as? String, next)
        restored.removeValue(forAnnotationKey: key)
        restored.contents = "Again"
        let cleared = try XCTUnwrap(PDFDocument(data: redrawn.serialized()))
        XCTAssertNil(try XCTUnwrap(cleared.page(at: 0)?.annotations.first).value(forAnnotationKey: key))
    }

    @MainActor func testRepeatedExplicitAnnotationNamesAreNotLibraryIdentities() throws {
        let data = fixture("")
        let doc = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(doc.page(at: 0))
        for i in 0..<2 {
            let note = PDFAnnotation(bounds: CGRect(x: 15 + i * 25, y: 25, width: 20, height: 20), forType: .text)
            note.contents = "note \(i)"
            XCTAssertTrue(note.setValue("same", forAnnotationKey: .name))
            page.addAnnotation(note)
        }
        let saved = try doc.serialized()
        let reopened = try XCTUnwrap(PDFDocument(data: saved))
        let marks = try XCTUnwrap(reopened.page(at: 0)).annotations
        XCTAssertEqual(marks.compactMap { $0.value(forAnnotationKey: .name) as? String }, ["same", "same"])
        XCTAssertEqual(marks.compactMap(\.contents), ["note 0", "note 1"])
        let entry = PDFSnapshotAnnotation(page: 1, name: "same", bounds: marks[0].bounds, contents: "sample",
            author: "A", modified: nil, opacity: 1, action: .note(at: CGPoint(x: 25, y: 35), text: "sample", color: .yellow))
        XCTAssertThrowsError(try PDFEditingDocument.snapshotting(data, removing: [:], adding: [entry, entry]))
        XCTAssertThrowsError(try PDFEditingDocument.snapshotting(saved, removing: [:], adding: [entry]))
        XCTAssertThrowsError(try PDFEditingDocument.snapshotting(saved, removing: ["same": 1], adding: []))
    }

    @MainActor func testCombSetterPersistsAndRegeneratesTextField() throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
        let page = try XCTUnwrap(doc.page(at: 0))
        let widget = PDFAnnotation(bounds: CGRect(x: 10, y: 30, width: 75, height: 24),
                                   forType: .widget, withProperties: nil)
        widget.widgetFieldType = .text
        widget.fieldName = "Code"
        widget.widgetStringValue = "ABC"
        widget.hasComb = true
        page.addAnnotation(widget)
        XCTAssertThrowsError(try doc.serialized())
        widget.maximumLength = 5
        let data = try doc.serialized()
        let loaded = try XCTUnwrap(PDFDocument(data: data))
        let field = try XCTUnwrap(loaded.page(at: 0)?.annotations.first)
        XCTAssertTrue(field.hasComb)
        field.hasComb = false
        field.hasComb = true
        XCTAssertEqual(try loaded.serialized(), data)
        field.hasComb = false
        let regular = try XCTUnwrap(PDFDocument(data: loaded.serialized()))
        let text = try XCTUnwrap(regular.page(at: 0)?.annotations.first)
        XCTAssertFalse(text.hasComb)
        XCTAssertEqual(text.maximumLength, 5)
        XCTAssertEqual(text.widgetStringValue, "ABC")
        text.hasComb = true
        let final = try XCTUnwrap(PDFDocument(data: regular.serialized()))
        XCTAssertTrue(try XCTUnwrap(final.page(at: 0)?.annotations.first).hasComb)
        func appearance(_ doc: PDFDocument) throws -> Data {
            let page = try XCTUnwrap(doc.page(at: 0))
            let list = try XCTUnwrap(PDFCoreTests.list(XCTUnwrap(page.oraclePage?.dictionary), "Annots"))
            var raw: CGPDFDictionaryRef?
            XCTAssertTrue(CGPDFArrayGetDictionary(list, 0, &raw))
            let form = try XCTUnwrap(dict(XCTUnwrap(raw), "AP"))
            return try decoded(XCTUnwrap(PDFCoreTests.stream(form, "N")))
        }
        XCTAssertNotEqual(try appearance(regular), try appearance(final))
    }

    @MainActor func testSwiftWidgetAndLinkDatesKeepFieldNamesAndTargets() throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
        let page = try XCTUnwrap(doc.page(at: 0))
        let date = Date(timeIntervalSince1970: 1700000000)
        let widget = PDFAnnotation(bounds: CGRect(x: 15, y: 40, width: 60, height: 20), forType: .widget, withProperties: nil)
        widget.fieldName = "Name"
        widget.widgetStringValue = "Amy"
        let link = PDFAnnotation(bounds: CGRect(x: 15, y: 15, width: 50, height: 10), forType: .link, withProperties: nil)
        link.url = URL(string: "https://example.org/")
        for item in [widget, link] {
            item.userName = "Reviewer"
            XCTAssertNil(item.userName)
            item.modificationDate = date
            page.addAnnotation(item)
        }
        let saved = try XCTUnwrap(PDFDocument(data: doc.serialized()))
        let items = try XCTUnwrap(saved.page(at: 0)?.annotations)
        XCTAssertEqual(items.map(\.modificationDate), [date, date])
        let field = try XCTUnwrap(items.first { $0.type == "Widget" })
        XCTAssertEqual(field.fieldName, "Name")
        XCTAssertNil(field.userName)
        field.widgetStringValue = "Bob"
        for item in items { item.modificationDate = nil }
        let result = try XCTUnwrap(PDFDocument(data: saved.serialized()))
        let final = try XCTUnwrap(result.page(at: 0)?.annotations)
        XCTAssertEqual(final.map(\.modificationDate), [nil, nil])
        XCTAssertEqual(final.first { $0.type == "Widget" }?.fieldName, "Name")
        XCTAssertEqual(final.first { $0.type == "Widget" }?.widgetStringValue, "Bob")
        XCTAssertEqual(final.first { $0.type == "Link" }?.url, link.url)
    }

    @MainActor func testSwiftLineEndpointsAndAppearance() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let styles: [PDFLineStyle] = [.none, .square, .circle, .diamond, .openArrow, .closedArrow]
        let bounds = CGRect(x: 14, y: 18, width: 64, height: 42)
        for (index, style) in styles.enumerated() {
            let last = styles[styles.count - index - 1]
            let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
            let line = PDFAnnotation(bounds: bounds, forType: .line, withProperties: nil)
            XCTAssertEqual(line.startPoint, CGPoint(x: 0.5, y: 0.5))
            XCTAssertEqual(line.endPoint, CGPoint(x: 63.5, y: 41.5))
            XCTAssertEqual(PDFAnnotation.lineStyle(fromName: PDFAnnotation.name(for: style)), style)
            line.startPoint = CGPoint(x: 10, y: 12)
            line.endPoint = CGPoint(x: 54, y: 31)
            line.startLineStyle = style
            line.endLineStyle = last
            line.border?.lineWidth = 2
            line.border?.dashPattern = [4, 2]
            line.color = .blue
            line.interiorColor = PDFAnnotationColor(red: 1, green: 0, blue: 0, alpha: 0.5)
            doc.page(at: 0)?.addAnnotation(line)
            let saved = try doc.serialized()
            let loaded = try XCTUnwrap(PDFDocument(data: saved))
            let mark = try XCTUnwrap(loaded.page(at: 0)?.annotations.first)
            XCTAssertEqual(mark.startLineStyle, style)
            XCTAssertEqual(mark.endLineStyle, last)
            XCTAssertEqual(mark.startPoint, line.startPoint)
            XCTAssertEqual(mark.endPoint, line.endPoint)
            XCTAssertEqual(try loaded.serialized(), saved)
            let standard = fixture("", annotation: """
                /Annots [<< /Subtype /Line /Rect [14 18 78 60] /L [24 30 68 49]
                /LE [\(PDFAnnotation.name(for: style)) \(PDFAnnotation.name(for: last))]
                /BS << /S /D /D [4 2] /W 2 >> /C [0 0 1] /IC [1 0 0] /ca 0.5 >>]
                """)
            let expected = try await pixels(standard)
            let actual = try await pixels(saved)
            XCTAssertEqual(actual, expected)
            XCTAssertGreaterThan(actual.filter { $0 < 240 }.count, 100)
            if style == .circle, let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("swift-line.pdf"))
            }
        }
        let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
        let invalid = PDFAnnotation(bounds: bounds, forType: .line, withProperties: nil)
        doc.page(at: 0)?.addAnnotation(invalid)
        invalid.startPoint = invalid.endPoint
        XCTAssertThrowsError(try doc.serialized())
        invalid.startPoint = CGPoint(x: -1, y: 0)
        XCTAssertThrowsError(try doc.serialized())
    }

    @MainActor func testSwiftLineRedrawPreservesDiscussion() async throws {
        for angle in [0, 90, 180, 270] {
            let source = fixture("", rotation: angle, annotation: "/Annots [10 0 R 11 0 R]", extraObjects: [
                "<< /Subtype /Line /Rect [14 18 78 60] /L [24 30 68 49] /C [0] /NM (line) /T (Ada) >>",
                "<< /Subtype /Text /IRT 10 0 R /Contents (Reply) /Rect [10 12 16 18] >>"
            ])
            let doc = try XCTUnwrap(PDFDocument(data: source))
            let item = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
            XCTAssertEqual(item.startLineStyle, .none)
            item.startPoint = CGPoint(x: 12, y: 30)
            item.endPoint = CGPoint(x: 48, y: 8)
            item.startLineStyle = .square
            item.endLineStyle = .openArrow
            item.bounds.origin.x += 2
            item.border?.lineWidth = 2
            item.contents = "方向"
            let saved = try doc.serialized()
            let reopened = try XCTUnwrap(PDFDocument(data: saved))
            let page = try XCTUnwrap(reopened.page(at: 0))
            let line = try XCTUnwrap(page.annotations.first)
            XCTAssertEqual(line.bounds, item.bounds)
            XCTAssertEqual(line.startPoint, item.startPoint)
            XCTAssertEqual(line.endPoint, item.endPoint)
            XCTAssertEqual(line.endLineStyle, .openArrow)
            XCTAssertEqual(line.border?.lineWidth, 2)
            XCTAssertEqual(line.contents, "方向")
            let entries = try XCTUnwrap(PDFCoreTests.list(XCTUnwrap(page.oraclePage?.dictionary), "Annots"))
            var raw: CGPDFDictionaryRef?
            XCTAssertTrue(CGPDFArrayGetDictionary(entries, 0, &raw))
            let fields = try XCTUnwrap(raw)
            XCTAssertEqual(try numbers(list(fields, "L"), 4), [28, 48, 64, 26])
            XCTAssertEqual(PDFCoreTests.string(fields, "T"), "Ada")
            XCTAssertEqual(PDFCoreTests.string(fields, "NM"), "line")
            let marks = try await PDFReadingDocument(data: saved).annotations(1)
            XCTAssertEqual(marks.last?.replyTo, 0)
            line.endLineStyle = .closedArrow
            let revised = try reopened.serialized()
            XCTAssertEqual(PDFDocument(data: revised)?.page(at: 0)?.annotations.first?.endLineStyle, .closedArrow)
        }
    }

    @MainActor func testSwiftInteriorColorUpdatesAndClearsFill() async throws {
        func center(_ data: Data) async throws -> [UInt8] {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240,
                size: CGSize(width: 240, height: 180), annotations: .screen)
            let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
            let offset = 90 * image.bytesPerRow + 120 * 4
            return Array(pixels[offset..<(offset + 3)])
        }
        for kind: PDFAnnotationSubtype in [.square, .circle] {
            let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
            let mark = PDFAnnotation(bounds: CGRect(x: 18, y: 20, width: 60, height: 40),
                                     forType: kind, withProperties: nil)
            mark.color = .blue
            mark.border?.lineWidth = 3
            mark.border?.dashPattern = [5, 2]
            mark.interiorColor = PDFAnnotationColor(red: 1, green: 0, blue: 0, alpha: 0.5)
            doc.page(at: 0)?.addAnnotation(mark)
            let first = try doc.serialized()
            let red = try await center(first)
            XCTAssertEqual(red, [127, 127, 255])
            let saved = try XCTUnwrap(PDFDocument(data: first))
            let item = try XCTUnwrap(saved.page(at: 0)?.annotations.first)
            XCTAssertEqual(try XCTUnwrap(item.interiorColor).cgColor.alpha, 0.5, accuracy: 0.001)
            XCTAssertEqual(try saved.serialized(), first)
            item.interiorColor = PDFAnnotationColor(red: 0, green: 1, blue: 0, alpha: 1)
            item.contents = "绿色区域"
            let changed = try saved.serialized()
            let green = try await center(changed)
            XCTAssertEqual(green, [0, 255, 0])
            let reopened = try XCTUnwrap(PDFDocument(data: changed))
            let edited = try XCTUnwrap(reopened.page(at: 0)?.annotations.first)
            XCTAssertEqual(edited.contents, "绿色区域")
            XCTAssertEqual(edited.border?.dashPattern as? [NSNumber], [5, 2])
            edited.interiorColor = nil
            let cleared = try reopened.serialized()
            let white = try await center(cleared)
            XCTAssertEqual(white, [255, 255, 255])
            XCTAssertNil(PDFDocument(data: cleared)?.page(at: 0)?.annotations.first?.interiorColor)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let subtype = String(kind.rawValue.dropFirst())
                try first.write(to: URL(fileURLWithPath: dir).appendingPathComponent("swift-filled-\(subtype).pdf"))
            }
        }
    }

    @MainActor func testSwiftInteriorColorPreservesLegacyFillAndDiscussion() async throws {
        let source = fixture("", annotation: "/Annots [10 0 R 11 0 R]", extraObjects: [
            "<< /Type /Annot /Subtype /Square /Rect [18 20 78 60] /IC [.5] /C [0] /CA .8 /ca .5 /BS << /W 0 >> /NM (shape) /T (Ada) >>",
            "<< /Type /Annot /Subtype /Text /IRT 10 0 R /Contents (Reply) /Rect [10 12 16 18] >>"
        ])
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240,
                size: CGSize(width: 240, height: 180), annotations: .screen)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let shape = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
        XCTAssertEqual(shape.border?.lineWidth, 0)
        XCTAssertEqual(try XCTUnwrap(shape.interiorColor).cgColor.alpha, 0.5, accuracy: 0.001)
        let before = try await pixels(source)
        shape.color = .red
        let saved = try doc.serialized()
        let after = try await pixels(saved)
        XCTAssertEqual(before, after)
        let reader = try PDFReadingDocument(data: saved)
        let items = try await reader.annotations(1)
        XCTAssertEqual(items.last?.replyTo, 0)
        let page = try XCTUnwrap(PDFDocument(data: saved)?.page(at: 0))
        let entries = try XCTUnwrap(PDFCoreTests.list(XCTUnwrap(page.oraclePage?.dictionary), "Annots"))
        var item: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFArrayGetDictionary(entries, 0, &item))
        let fields = try XCTUnwrap(item)
        XCTAssertEqual(try numbers(list(fields, "IC"), 1), [0.5])
        XCTAssertEqual(PDFCoreTests.string(fields, "NM"), "shape")
        XCTAssertEqual(PDFCoreTests.string(fields, "T"), "Ada")
        shape.interiorColor = nil
        let cleared = try doc.serialized()
        let empty = try await pixels(cleared)
        var blank = source
        let fillRange = try XCTUnwrap(blank.range(of: Data("/IC [.5]".utf8)))
        blank.replaceSubrange(fillRange, with: repeatElement(UInt8(32), count: fillRange.count))
        let reference = try await pixels(blank)
        XCTAssertEqual(empty, reference)
    }

    @MainActor func testSwiftWavesWithoutAppearanceMatchSavedCurves() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240,
                size: CGSize(width: 240, height: 180), annotations: .screen)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let blank = try await pixels(fixture(""))
        for quad in ["18 40 78 40 18 20 78 20", "18 20 78 20 78 40 18 40"] {
            let source = fixture("", annotation: "/Annots [10 0 R]", extraObjects: [
                "<< /Type /Annot /Subtype /Squiggly /Rect [18 20 78 40] /QuadPoints [\(quad)] /C [1 0 0] /SynomancerUnderlineStyle [1 6 1] >>"
            ])
            let before = try await pixels(source)
            XCTAssertNotEqual(before, blank)
            let doc = try XCTUnwrap(PDFDocument(data: source))
            let mark = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
            XCTAssertEqual(mark.underlineStyle, PDFUnderlineStyle(amplitude: 1, wavelength: 6, lineWidth: 1))
            try mark.regenerateAppearance()
            let after = try await pixels(doc.serialized())
            XCTAssertEqual(before, after)
            mark.underlineStyle?.amplitude = 11
            XCTAssertThrowsError(try doc.serialized())
            mark.underlineStyle = nil
            let plain = try await pixels(doc.serialized())
            XCTAssertNotEqual(after, plain)
        }
    }

    @MainActor func testSwiftBorderEditingAndAppearance() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240,
                size: CGSize(width: 240, height: 180), annotations: .screen)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for kind: PDFAnnotationSubtype in [.ink, .square, .circle, .link] {
            let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
            let mark = PDFAnnotation(bounds: CGRect(x: 16, y: 18, width: 54, height: 38),
                                     forType: kind, withProperties: nil)
            if kind == .ink {
                let line = PDFAnnotationPath()
                line.move(to: CGPoint(x: 3, y: 18))
                line.line(to: CGPoint(x: 50, y: 18))
                mark.add(line)
            }
            if kind == .link {
                XCTAssertNil(mark.border)
                mark.url = URL(string: "https://example.org")
            } else {
                XCTAssertEqual(mark.border?.lineWidth, 1)
            }
            mark.color = .blue
            let border = PDFBorder()
            border.style = .dashed
            XCTAssertEqual(border.dashPattern as? [NSNumber], [3, 2])
            border.lineWidth = 2.5
            border.dashPattern = [6, 4]
            mark.border = border
            doc.page(at: 0)?.addAnnotation(mark)
            let bytes = try doc.serialized()
            let dashed = try await pixels(bytes)
            let reopened = try XCTUnwrap(PDFDocument(data: bytes))
            let item = try XCTUnwrap(reopened.page(at: 0)?.annotations.first)
            let loaded = try XCTUnwrap(item.border)
            XCTAssertEqual(loaded.style, .dashed)
            XCTAssertEqual(loaded.dashPattern as? [NSNumber], [6, 4])
            XCTAssertEqual(loaded.lineWidth, 2.5)
            XCTAssertEqual(try reopened.serialized(), bytes)
            loaded.style = .solid
            let solid = try await pixels(reopened.serialized())
            func coverage(_ data: Data) -> Int {
                stride(from: 0, to: data.count, by: 4).filter { data[$0 + 2] < 128 }.count
            }
            XCTAssertGreaterThan(coverage(dashed), 0)
            XCTAssertGreaterThan(coverage(solid), coverage(dashed))
            loaded.lineWidth = 4
            item.contents = "加粗"
            let thicker = try reopened.serialized()
            let wide = try await pixels(thicker)
            XCTAssertGreaterThan(coverage(wide), coverage(solid))
            let saved = try XCTUnwrap(PDFDocument(data: thicker))
            let last = try XCTUnwrap(saved.page(at: 0)?.annotations.first)
            XCTAssertEqual(last.contents, "加粗")
            XCTAssertEqual(last.border?.lineWidth, 4)
            XCTAssertEqual(last.border?.style, .solid)
            XCTAssertEqual(last.url, mark.url)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let subtype = String(kind.rawValue.dropFirst())
                try bytes.write(to: URL(fileURLWithPath: dir).appendingPathComponent("swift-border-\(subtype).pdf"))
            }
        }
    }

    @MainActor func testSwiftBorderLegacyAndInvalidValues() throws {
        let fields = "/Annots [<< /Subtype /Square /Border [0 0 3 [5 2]] /Rect [20 20 60 50] /C [1 0 0] >>]"
        let doc = try XCTUnwrap(PDFDocument(data: fixture("", annotation: fields)))
        let mark = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
        let border = try XCTUnwrap(mark.border)
        XCTAssertEqual(border.lineWidth, 3)
        XCTAssertEqual(border.dashPattern as? [NSNumber], [5, 2])
        border.lineWidth = .nan
        XCTAssertThrowsError(try doc.serialized())
        border.lineWidth = 2
        for invalid: [Any] in [[0, 0], [-1, 2], ["3", 2], [1, Double.infinity]] {
            border.dashPattern = invalid
            XCTAssertThrowsError(try doc.serialized())
        }
        border.dashPattern = [7, 4]
        let saved = try XCTUnwrap(PDFDocument(data: doc.serialized()))
        XCTAssertEqual(saved.page(at: 0)?.annotations.first?.border?.dashPattern as? [NSNumber], [7, 4])
    }

    @MainActor func testMarkupQuadsDrivePageViewerAndExcerptHits() async throws {
        for angle in [0, 90, 180, 270] {
            let source = fixture("BT /F 7 Tf 23 33 Td (A) Tj 0 16 Td (B) Tj ET", rotation: angle,
                annotation: "/Annots [10 0 R 11 0 R]", baseFont: "Helvetica", extraObjects: [
                    "<< /Subtype /Square /Rect [20 43 36 55] >>",
                    "<< /Subtype /Highlight /Rect [17 14 79 59] /QuadPoints [18 40 78 58 18 28 78 46 18 15 48 15 48 23 18 23] >>"
                ])
            let doc = try XCTUnwrap(PDFDocument(data: source))
            let page = try XCTUnwrap(doc.page(at: 0))
            let reader = try PDFReadingDocument(data: source)
            let entries = try await reader.annotations(1)
            let entry = try XCTUnwrap(entries.last)
            XCTAssertEqual(entry.markupQuadrilaterals.count, 2)
            let geometry = try PageGeometry(XCTUnwrap(page.pageRef))
            for (point, expected) in [(CGPoint(x: 25, y: 36), "Highlight"),
                                      (CGPoint(x: 25, y: 49), "Square"),
                                      (CGPoint(x: 42, y: 18), "Highlight"),
                                      (CGPoint(x: 70, y: 32), nil),
                                      (CGPoint(x: 24, y: 25), nil)] {
                XCTAssertEqual(page.annotation(at: point)?.type, expected)
                let p = point.applying(geometry.userToPage)
                XCTAssertEqual(entry.markupQuadrilaterals.contains { $0.contains(.init(x: p.x, y: p.y)) },
                               expected == "Highlight")
            }
            let coverage = try await reader.markupCoverage(1, displayWidth: nil, slots: [1])
            XCTAssertEqual(coverage.excerpts[1], "A")
            XCTAssertEqual(coverage.ranges[1]?.count, 1)
        }
    }

    @MainActor func testMarkupRepaintRetainsPerimeterOrder() async throws {
        for kind in ["Highlight", "Underline", "StrikeOut", "Squiggly"] {
            var reference: Data?
            for points in ["18 40 78 58 18 28 78 46", "18 28 78 46 78 58 18 40"] {
                let source = fixture("", rotation: 90, annotation: "/Annots [10 0 R]", extraObjects: [
                    "<< /Subtype /\(kind) /Rect [16 24 80 60] /QuadPoints [\(points)] /C [1 0 0] >>"
                ])
                let doc = try XCTUnwrap(PDFDocument(data: source))
                let mark = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
                mark.color = .blue
                let saved = try doc.serialized()
                let reopened = try XCTUnwrap(PDFDocument(data: saved))
                XCTAssertEqual(reopened.page(at: 0)?.annotations.first?.quadrilateralPoints, mark.quadrilateralPoints)
                let image = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 180,
                    size: CGSize(width: 180, height: 240), annotations: .screen)
                let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
                if let reference { XCTAssertEqual(pixels, reference, kind) }
                else { reference = pixels }
            }
        }
    }

    @MainActor func testExplicitAnnotationArtworkScreenPrintAndTransfer() async throws {
        func pixels(_ data: Data, printing: Bool = false) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 180,
                size: CGSize(width: 180, height: 240), annotations: printing ? .print : .screen)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let canvas = try PDFVectorAppearance(size: .init(width: 50, height: 30), commands: [
            .fill([.move(.init(x: 0, y: 0)), .line(.init(x: 50, y: 0)), .line(.init(x: 0, y: 30)), .close],
                  color: .init(red: 0, green: 0, blue: 1)),
            .text("审阅", in: .init(origin: .init(x: 15, y: 8), size: .init(width: 32, height: 20)),
                  size: 10, color: .init(red: 1, green: 0, blue: 0))
        ])
        let source = fixture("", rotation: 90)
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let box = CGRect(x: 18, y: 20, width: 60, height: 40)
        let mark = PDFAnnotation(bounds: box, forType: .square)
        mark.appearance = .vector(canvas)
        mark.shouldPrint = true
        doc.page(at: 0)?.addAnnotation(mark)
        let saved = try doc.serialized()
        let screen = try await pixels(saved)
        let printed = try await pixels(saved, printing: true)
        let blank = try await pixels(source)
        XCTAssertNotEqual(screen, blank)
        XCTAssertEqual(screen, printed)
        let original = try XCTUnwrap(PDFDocument(data: saved))
        let loaded = try XCTUnwrap(original.page(at: 0)?.annotations.first)
        let art = try XCTUnwrap(loaded.importedAppearance)
        let records = try await PDFReadingDocument(data: saved).annotations(1)
        XCTAssertEqual(records.first?.hasCustomAppearance, true)
        var edit = PDFEdit(page: 1, action: .comment(index: 0, text: "Keep artwork"))
        edit.annotationColor = .init(red: 0, green: 1, blue: 0)
        XCTAssertThrowsError(try PDFEditingDocument.applying([edit], to: saved, calculation: nil))
        let target = try XCTUnwrap(PDFDocument(data: source))
        let circle = PDFAnnotation(bounds: box, forType: .circle)
        circle.appearance = .imported(art)
        target.page(at: 0)?.addAnnotation(circle)
        let moved = try await pixels(target.serialized())
        XCTAssertEqual(screen, moved)
        loaded.color = .green
        loaded.contents = "New comment"
        let edited = try await pixels(original.serialized())
        XCTAssertEqual(screen, edited)
        loaded.appearance = .automatic
        let restored = try await pixels(original.serialized())
        XCTAssertNotEqual(screen, restored)
        let link = PDFAnnotation(bounds: box, forType: .link)
        link.appearance = .vector(canvas)
        XCTAssertThrowsError(try link.validate())
        target.page(at: 0)?.addAnnotation(link)
        XCTAssertThrowsError(try target.serialized())
    }

    @MainActor func testPressureInkReplayAndViewerEdits() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 180,
                size: CGSize(width: 180, height: 240), annotations: .screen)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let fields = "/Subtype /Ink /Rect [12 12 84 62] /InkList [[18 20 31 43 56 21 77 50]] /BS << /W 5 >> /C [1 0 0]"
        let source = fixture("", rotation: 90, annotation: "/Annots [10 0 R]", extraObjects: [
            "<< \(fields) /SynomancerPen [2 1 [0 .25 1 .5]] >>"
        ])
        let before = try await pixels(source)
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let mark = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
        let style = PDFPenStyle(tip: .fountain, width: 5, pressureSamples: [[0, 0.25, 1, 0.5]])
        XCTAssertEqual(mark.penStyle, style)
        try mark.regenerateAppearance()
        let saved = try doc.serialized()
        let after = try await pixels(saved)
        XCTAssertEqual(before, after)
        var edit = PDFEdit(page: 1, action: .comment(index: 0, text: "Pressure"))
        edit.annotationColor = .init(red: 0, green: 0, blue: 1)
        let blue = try PDFEditingDocument.applying([edit], to: saved, calculation: nil)
        let items = try await PDFReadingDocument(data: blue).annotations(1)
        XCTAssertEqual(items.first?.penStyle, style)
        let tinted = try await pixels(blue)
        XCTAssertNotEqual(tinted, before)
        edit.changeTaper = false
        let round = try PDFEditingDocument.applying([edit], to: blue, calculation: nil)
        let reread = try XCTUnwrap(PDFDocument(data: round))
        let result = try XCTUnwrap(reread.page(at: 0)?.annotations.first)
        XCTAssertEqual(result.penStyle?.tip, .round)
        XCTAssertEqual(result.penStyle?.pressureSamples, style.pressureSamples)
        result.penStyle?.pressureSensitivity = 0
        let uniform = try await pixels(reread.serialized())
        let varying = try await pixels(round)
        XCTAssertNotEqual(uniform, varying)
        for row in ["[0 .2]", "[0 1 2 0]", "[0 0 0 0] [1 1]"] {
            let bad = fixture("", annotation: "/Annots [10 0 R]", extraObjects: [
                "<< \(fields) /SynomancerPen [2 1 \(row)] >>"
            ])
            let badDoc = try XCTUnwrap(PDFDocument(data: bad))
            let ink = try XCTUnwrap(badDoc.page(at: 0)?.annotations.first)
            XCTAssertFalse(ink.canEditInkAppearance)
            XCTAssertEqual(try badDoc.serialized(), bad)
            XCTAssertThrowsError(try ink.regenerateAppearance())
        }
    }

    @MainActor func testSwiftInkRejectsUnsafeEdits() throws {
        for flags in ["/F 128", "/BS << /W 2 /S /D /D [0 0] >>"] {
            let fields = "/Annots [<< /Type /Annot /Subtype /Ink /Rect [20 20 60 50] /InkList [[22 23 40 42]] \(flags) >>]"
            let doc = try XCTUnwrap(PDFDocument(data: fixture("", annotation: fields)))
            let ink = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
            XCTAssertEqual(ink.paths?.first?.currentPoint, CGPoint(x: 20, y: 22))
            ink.paths?.first?.line(to: CGPoint(x: 30, y: 15))
            XCTAssertThrowsError(try doc.serialized())
        }
    }
    #endif

    @MainActor func testSwiftLinkColorAndContentsRoundTrip() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240,
                size: CGSize(width: 240, height: 180), annotations: .screen)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let source = fixture("0 g 10 12 4 4 re f")
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let page = try XCTUnwrap(doc.page(at: 0))
        let link = PDFAnnotation(bounds: CGRect(x: 20, y: 22, width: 30, height: 16), forType: .link, withProperties: nil)
        link.url = URL(string: "https://example.org/first")
        link.contents = "打开资料 (1) 🌐"
        link.color = PDFAnnotationColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        page.addAnnotation(link)
        let created = try doc.serialized()
        let originalPixels = try await pixels(source), red = try await pixels(created)
        XCTAssertNotEqual(red, originalPixels)
        let edited = try XCTUnwrap(PDFDocument(data: created))
        let mark = try XCTUnwrap(edited.page(at: 0)?.annotations.first)
        XCTAssertEqual(mark.contents, link.contents)
        XCTAssertEqual(mark.url, link.url)
        XCTAssertEqual(mark.color.cgColor.alpha, 0.5, accuracy: 0.001)
        mark.contents = "修改后的备注"
        mark.color = PDFAnnotationColor(red: 0, green: 0, blue: 1, alpha: 1)
        mark.bounds = CGRect(x: 23, y: 26, width: 48, height: 22)
        mark.url = URL(string: "https://example.org/second")
        let saved = try edited.serialized()
        let reopened = try XCTUnwrap(PDFDocument(data: saved))
        let final = try XCTUnwrap(reopened.page(at: 0)?.annotations.first)
        XCTAssertEqual(final.contents, mark.contents)
        XCTAssertEqual(final.url, mark.url)
        XCTAssertEqual(final.bounds, mark.bounds)
        let blue = try await pixels(saved)
        XCTAssertNotEqual(blue, red)
        XCTAssertTrue(stride(from: 0, to: blue.count, by: 4).contains { blue[$0] == 255 && blue[$0 + 2] == 0 })
        final.contents = nil
        let cleared = try PDFDocument(data: reopened.serialized())
        XCTAssertNil(cleared?.page(at: 0)?.annotations.first?.contents)
        XCTAssertEqual(cleared?.page(at: 0)?.annotations.first?.url, mark.url)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("swift-link-style.pdf"))
        }
    }

    @MainActor func testSwiftLinkCommentPreservesAuthoredAppearanceAndDestination() throws {
        let fields = """
            /Annots [<< /Type /Annot /Subtype /Link /Rect [15 20 50 40]
            /QuadPoints [15 20 50 20 50 40 15 40] /Border [0 0 2] /C [1 0 0]
            /AP << /N 5 0 R >> /Dest [3 0 R /FitH 42] /Contents (old) >>]
            """
        let doc = try XCTUnwrap(PDFDocument(data: fixture("", rotation: 90,
            form: "1 0 0 rg 0 0 10 10 re f", annotation: fields)))
        let link = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
        link.contents = "保留原外观"
        let data = try doc.serialized()
        let saved = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertEqual(saved.page(at: 0)?.annotations.first?.contents, link.contents)
        let bytes = String(decoding: data, as: UTF8.self)
        for field in ["/N 5 0 R", "/FitH 42", "15 20 50 20 50 40 15 40", "/Border [0 0 2]"] {
            XCTAssertTrue(bytes.components(separatedBy: "startxref").dropFirst().joined().contains(field), field)
        }
        link.color = .blue
        XCTAssertThrowsError(try doc.serialized())
        let locked = try XCTUnwrap(PDFDocument(data: fixture("", annotation: fields.replacingOccurrences(
            of: "/Subtype /Link", with: "/Subtype /Link /F 128"))))
        locked.page(at: 0)?.annotations.first?.contents = "locked"
        XCTAssertThrowsError(try locked.serialized())
    }

    @MainActor func testJournalLinksPreserveAuthoredViewsAndGeometry() async throws {
        let source = fixture("", rotation: 90, annotation: """
            /Annots [
              << /Subtype /Link /Rect [12 20 32 30] /QuadPoints [] /Dest [10 0 R /FitH 51] >>
              << /Subtype /Link /Rect [12 20 32 30] /QuadPoints [12 30 32 30 12 20 32 20]
                 /A << /S /GoTo /D [10 0 R /FitR 10 20 60 70] >> >>
              << /Subtype /Link /F 128 /Rect [30 30 50 40] /Dest [10 0 R /Fit] >>
            ]
            """, second: "")
        let box = CGRect(x: 12, y: 20, width: 20, height: 10)
        let moved = CGRect(x: 20, y: 25, width: 40, height: 15)
        let movedLegacy = try PDFEditingDocument.editingLinks(source, regions: [(1, moved)], target: nil,
                                                               replacing: (1, box, 0), preserveDestination: true)
        let legacyDocument = try XCTUnwrap(PDFDocument(data: movedLegacy))
        let legacyPage = try XCTUnwrap(legacyDocument.page(at: 0))
        XCTAssertEqual(legacyPage.annotations.map(\.bounds), [moved, box, CGRect(x: 30, y: 30, width: 20, height: 10)])
        let legacyTail = String(decoding: movedLegacy.dropFirst(source.count), as: UTF8.self)
        XCTAssertFalse(legacyTail.contains("/QuadPoints []"))
        XCTAssertTrue(legacyTail.contains("/FitH 51"))
        let updated = try PDFEditingDocument.editingLinks(source, regions: [(1, moved)], target: .page(1),
            replacing: (1, box, 1), preserveDestination: true)
        XCTAssertTrue(updated.starts(with: source))
        let tail = String(decoding: updated.dropFirst(source.count), as: UTF8.self)
        XCTAssertTrue(tail.contains("/FitH 51"))
        XCTAssertTrue(tail.contains("/FitR 10 20 60 70"))
        XCTAssertTrue(tail.contains("20.000000 40.000000 60.000000 40.000000 20.000000 25.000000 60.000000 25.000000"))
        let before = try await PDFReadingDocument(data: updated).annotations(1)
        XCTAssertEqual(before.map(\.link), [.page(2), .page(2), .page(2)])
        let url = URL(string: "https://example.com/new?q=%20")!
        let changed = try PDFEditingDocument.editingLinks(updated, regions: [(1, box)], target: .web(url),
                                                          replacing: (1, moved, 0))
        let after = try await PDFReadingDocument(data: changed).annotations(1)
        XCTAssertEqual(after.map(\.link), [.page(2), .web(url), .page(2)])
        XCTAssertEqual(after[0].bounds, after[1].bounds)
        let deleted = try PDFEditingDocument.editingLinks(changed, regions: [], target: nil, replacing: (1, box, 1))
        let kept = try await PDFReadingDocument(data: deleted).annotations(1)
        XCTAssertEqual(kept.map(\.link), [.page(2), .page(2)])
        XCTAssertThrowsError(try PDFEditingDocument.editingLinks(deleted, regions: [], target: nil, replacing: (1, box, 1)))
        XCTAssertThrowsError(try PDFEditingDocument.editingLinks(source, regions: [], target: nil,
            replacing: (1, CGRect(x: 30, y: 30, width: 20, height: 10), 0)))
        XCTAssertThrowsError(try PDFEditingDocument.editingLinks(source, regions: [(2, box)], target: .page(1),
                                                                 replacing: (1, box, 0)))
        XCTAssertThrowsError(try PDFEditingDocument.editingLinks(source, regions: [(1, box)], target: .page(3), replacing: nil))
    }

    @MainActor func testLinkQuadsFallbackAndNativeResize() throws {
        let initial = CGRect(x: 12, y: 20, width: 40, height: 20)
        let resized = CGRect(x: 20, y: 23, width: 60, height: 30)
        let hit = CGPoint(x: 17, y: 24)
        let gap = CGPoint(x: 31, y: 30)
        let resizedHit = CGPoint(x: 27.5, y: 29)
        let resizedGap = CGPoint(x: 48.5, y: 38)
        let valid = "[12 20 22 20 22 29 12 29 40 32 52 32 52 40 40 40]"
        let invalid = ["", "/QuadPoints []", "/QuadPoints /Invalid", "/QuadPoints [12 20]",
                       "/QuadPoints [12 20 53 20 53 40 12 40]",
                       "/QuadPoints [12 20 22 20 22 20 12 20]", "/QuadPoints 10 0 R"]
        for field in ["/QuadPoints \(valid)"] + invalid {
            let source = fixture("", rotation: 270, annotation: """
                /Annots [<< /Subtype /Link /Rect [12 20 52 40] \(field) /Dest [3 0 R /Fit] >>]
                """, extraObjects: ["[]"])
            let hasValidQuads = field == "/QuadPoints \(valid)"
            let document = try XCTUnwrap(PDFDocument(data: source))
            let page = try XCTUnwrap(document.page(at: 0))
            let link = try XCTUnwrap(page.annotations.first)
            XCTAssertEqual(link.bounds, initial)
            XCTAssertTrue(page.annotation(at: hit) === link)
            XCTAssertEqual(page.annotation(at: gap) === link, !hasValidQuads)

            link.bounds = resized
            XCTAssertTrue(page.annotation(at: resizedHit) === link)
            XCTAssertEqual(page.annotation(at: resizedGap) === link, !hasValidQuads)
            let result = try document.serialized()
            let raw = try PDFDocumentRef(data: result)
            let entry = try XCTUnwrap(raw.page(at: 1)?.dictionary["Annots"]?[0])
            if hasValidQuads {
                let transformed = "20.000000 23.000000 35.000000 23.000000 35.000000 36.500000 20.000000 36.500000 "
                    + "62.000000 41.000000 80.000000 41.000000 80.000000 53.000000 62.000000 53.000000"
                XCTAssertTrue(String(decoding: result.dropFirst(source.count), as: UTF8.self).contains(transformed))
            } else {
                XCTAssertNil(entry["QuadPoints"])
            }
            let reopened = try XCTUnwrap(PDFDocument(data: result))
            let saved = try XCTUnwrap(reopened.page(at: 0))
            XCTAssertEqual(saved.annotations.first?.bounds, resized)
            XCTAssertEqual(saved.annotations.first?.destination?.page, saved)
            XCTAssertEqual(saved.annotation(at: resizedHit)?.type, "Link")
            XCTAssertEqual(saved.annotation(at: resizedGap)?.type, hasValidQuads ? nil : "Link")
        }
    }

    @MainActor func testJournalLinksLandAtRotatedCropOrigin() async throws {
        for (rotation, origin) in [(0, "8.000000 70.000000"), (90, "8.000000 10.000000"),
                                   (180, "88.000000 10.000000"), (270, "88.000000 70.000000")] {
            let source = fixture("", rotation: rotation, second: "")
            let rect = CGRect(x: 6, y: 6, width: 18, height: 18)
            let changed = try PDFEditingDocument.editingLinks(source, regions: [(1, rect), (2, rect)],
                                                              target: .page(1), replacing: nil)
            let tail = String(decoding: changed.dropFirst(source.count), as: UTF8.self)
            XCTAssertEqual(tail.components(separatedBy: "/XYZ \(origin) null").count, 3)
            let doc = try PDFReadingDocument(data: changed)
            for page in 1...2 {
                let links = try await doc.annotations(page)
                XCTAssertEqual(links.first?.link, .page(1))
            }
        }
    }

    @MainActor func testEditLinksAcrossPageMoves() async throws {
        let editor = try PDFEditingDocument(data: fixture("", rotation: 90, second: ""))
        let rect = CGRect(x: 6, y: 9, width: 28, height: 12)
        let web = try XCTUnwrap(URL(string: "https://example.org/book?q=(a)&v=%20#top"))
        func edit(_ action: PDFPageEdit, page: Int = 1) async throws {
            try await editor.apply([.init(page: page, action: action)], expected: editor.revision)
        }
        func links(_ page: Int) async throws -> [PDFReadingAnnotation] {
            try await PDFReadingDocument(data: editor.data).annotations(page)
        }
        try await edit(.link(in: rect, to: .page(2)))
        let first = try await links(1)
        XCTAssertEqual(first.first?.link, .page(2))
        XCTAssertEqual(first.first?.bounds, rect)
        try await editor.organize(.moveLater, page: 1, expected: editor.revision)
        let moved = try await links(2)
        XCTAssertEqual(moved.first?.link, .page(1))
        try await edit(.retarget(index: 0, to: .web(web)), page: 2)
        let changed = try await links(2)
        XCTAssertEqual(changed.first?.link, .web(web))
        XCTAssertEqual(changed.first?.bounds, rect)
        _ = try await PDFMetalDocument(data: editor.data).render(page: 2, pixels: CGSize(width: 60, height: 80))
        let revision = await editor.revision
        for target in [PDFReadingLink.page(0), .page(3), .web(URL(fileURLWithPath: "/tmp")),
                       .web(URL(string: "https://user:secret@example.org")!)] {
            do {
                try await edit(.retarget(index: 0, to: target), page: 2)
                XCTFail("Invalid destination accepted")
            } catch is PDFUnsupported {}
        }
        let unchanged = await editor.revision
        XCTAssertEqual(unchanged, revision)
        try await edit(.retarget(index: 0, to: .page(1)), page: 2)
        let internalLink = try await links(2)
        XCTAssertEqual(internalLink.first?.link, .page(1))
        try await edit(.remove(index: 0), page: 2)
        let removed = try await links(2)
        XCTAssertTrue(removed.isEmpty)
        await editor.undo()
        let restored = try await links(2)
        XCTAssertEqual(restored.first?.link, .page(1))
    }

    @MainActor func testStyledTextAndCalloutAfterMoveAndRewrite() async throws {
        XCTAssertThrowsError(try PDFTextBoxStyle(points: [.zero]))
        XCTAssertThrowsError(try PDFTextBoxStyle(rotation: 15))
        XCTAssertThrowsError(try PDFTextBoxStyle(dash: [0]))
        func read(_ data: Data) throws -> (line: [Double], margins: [Double], rotation: Int, style: [Double]) {
            let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: data as CFData)!))
            defer { withExtendedLifetime(doc) {} }
            let page = try XCTUnwrap(doc.page(at: 1)?.dictionary)
            let items = try XCTUnwrap(list(page, "Annots"))
            var entry: Dict?
            XCTAssertTrue(CGPDFArrayGetDictionary(items, 0, &entry))
            let item = try XCTUnwrap(entry)
            XCTAssertEqual(PDFCoreTests.name(item, "IT"), "FreeTextCallout")
            XCTAssertEqual(PDFCoreTests.name(item, "LE"), "ClosedArrow")
            XCTAssertEqual(string(item, "SynomancerFont"), "Helvetica")
            XCTAssertEqual(try numbers(list(XCTUnwrap(dict(item, "BS")), "D"), 2), [4, 3])
            return try (numbers(list(item, "CL"), 6), numbers(list(item, "RD"), 4),
                        integer(item, "Rotate"), numbers(list(item, "SynomancerTextStyle"), 14))
        }
        for (index, rotation) in [0, 90, 180, 270].enumerated() {
            let data = fixture("", rotation: rotation)
            let anchor = CGRect(x: 24, y: 10, width: 30, height: 32)
            let leader = [CGPoint(x: 5, y: 39), CGPoint(x: 16, y: 26), CGPoint(x: 24, y: 26)]
            let style = try PDFTextBoxStyle(font: "Helvetica", size: 9, rotation: index.isMultiple(of: 2) ? 90 : 180,
                ink: .init(.red, alpha: 0.85), paper: .init(.yellow, alpha: 0.4),
                points: leader, ending: .closed, border: .init(.init(red: 0, green: 0, blue: 1)), width: 2, dash: [4, 3])
            let editor = try PDFEditingDocument(data: data)
            let edit = PDFPageEdit.styledText(in: anchor, text: "初稿", style: style)
            try await editor.apply([.init(page: 1, action: edit)], expected: editor.revision)
            let saved = await editor.data
            let first = try read(saved)
            let reader = try PDFReadingDocument(data: saved)
            let geometry = try await reader.geometry(1)
            let map = geometry.userToPage.inverted()
            let item = try await reader.annotations(1).first
            XCTAssertEqual(item?.kind, "FreeText")
            XCTAssertEqual(first.line, leader.map { $0.applying(map) }.flatMap { [Double($0.x), Double($0.y)] })
            XCTAssertEqual(try numberString(first.style[4]), "0.850000")
            XCTAssertEqual(try numberString(first.style[8]), "0.400000")
            let reopened = try PDFEditingDocument(data: saved)
            let delta = CGSize(width: 2, height: 3)
            try await reopened.apply([.init(page: 1, action: .move(index: 0, by: delta))], expected: reopened.revision)
            let moved = await reopened.data
            try await reopened.apply([.init(page: 1, action: .comment(index: 0, text: "改稿\nAB"))], expected: reopened.revision)
            let changed = await reopened.data
            let after = try read(changed)
            let translated = leader.map { CGPoint(x: $0.x + 2, y: $0.y + 3).applying(map) }
            XCTAssertEqual(after.line, translated.flatMap { [Double($0.x), Double($0.y)] })
            XCTAssertEqual(first.margins, after.margins)
            XCTAssertEqual(first.rotation, after.rotation)
            XCTAssertEqual(first.style, after.style)
            let final = try await PDFReadingDocument(data: changed).annotations(1).first
            XCTAssertEqual(final?.contents, "改稿\nAB")
            XCTAssertEqual(final?.identifier, item?.identifier)
            XCTAssertEqual(final?.bounds, item?.bounds.offsetBy(dx: 2, dy: 3))
            let width = geometry.size.width * 3
            let before = try await PDFMetalDocument(data: moved).pageImage(page: 1, width: width)
            let updated = try await PDFMetalDocument(data: changed).pageImage(page: 1, width: width)
            let a = try XCTUnwrap(before.dataProvider?.data) as Data
            let b = try XCTUnwrap(updated.dataProvider?.data) as Data
            XCTAssertNotEqual(a, b)
            for y in 0..<updated.height {
                let row = y * updated.bytesPerRow
                XCTAssertEqual(a[row..<(row + 20 * 3 * 4)], b[row..<(row + 20 * 3 * 4)])
            }
            await reopened.undo()
            let undo = await reopened.data
            XCTAssertEqual(undo, moved)
        }
    }

    @MainActor func testInlineNoteFitsInsideCrop() async throws {
        let data = fixture("", rotation: 90)
        for angle in [0, 90] {
            let anchor = CGRect(x: 82, y: 10, width: 6, height: 10)
            let style = try PDFTextBoxStyle(size: 11, rotation: angle, autoFit: true)
            let note = PDFSnapshotAnnotation(page: 1, name: "inline", bounds: anchor, contents: "行内便签",
                author: "test", modified: nil, opacity: 1, action: .styledText(in: anchor, text: "行内便签", style: style))
            let result = try PDFEditingDocument.snapshotting(data, removing: [:], adding: [note])
            let items = try await PDFReadingDocument(data: result).annotations(1)
            let item = try XCTUnwrap(items.first)
            XCTAssertEqual(item.kind, "FreeText")
            XCTAssertTrue(CGRect(x: 0, y: 0, width: 60, height: 80).contains(item.bounds))
            XCTAssertGreaterThanOrEqual(min(item.bounds.width, item.bounds.height), 24)
            _ = try await PDFMetalDocument(data: result).pageImage(page: 1, width: 120)
        }
    }

    @MainActor func testVectorStampRoundTripAndRelabel() async throws {
        XCTAssertThrowsError(try PDFVectorStamp(name: "Bad /Name", label: "A", color: .red))
        XCTAssertThrowsError(try PDFVectorStamp(name: "Signature", label: " ", color: .red))
        XCTAssertThrowsError(try PDFVectorStamp(name: "Custom", label: "A", rotation: 45, color: .red))
        for (i, name) in ["Custom", "Signature", "Revised", "Witness", "SignHere", "InitialHere",
                          "Check", "Cross", "BlackCheck", "BlackCross", "Approved"].enumerated() {
            let angle = i % 4 * 90
            let original = fixture("", rotation: angle)
            let box = CGRect(x: 5, y: 8, width: 48, height: 28)
            let stamp = try PDFVectorStamp(name: name, label: "审核 River", detail: name == "Revised" ? "12:30" : nil,
                                           rotation: angle, color: .red)
            let editor = try PDFEditingDocument(data: original)
            try await editor.apply([.init(page: 1, action: .vectorStamp(in: box, stamp: stamp))], expected: editor.revision)
            let bytes = await editor.data
            XCTAssertTrue(bytes.starts(with: original))
            let payload = String(decoding: bytes.dropFirst(original.count), as: UTF8.self)
            XCTAssertTrue(payload.contains("/Name /" + name))
            XCTAssertFalse(payload.contains("/Subtype /Image"))
            let reader = try PDFReadingDocument(data: bytes)
            let item = try await reader.annotations(1).first
            XCTAssertEqual(item?.kind, "Stamp")
            XCTAssertEqual(item?.bounds, box)
            XCTAssertEqual(item?.contents, name == "Revised" ? "审核 River\n12:30" : "审核 River")
            let size = try await reader.geometry(1).size
            func pixels(_ data: Data) async throws -> Data {
                let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 3 * size.width)
                return try XCTUnwrap(image.dataProvider?.data) as Data
            }
            let before = try await pixels(bytes)
            let blank = try await pixels(original)
            XCTAssertNotEqual(before, blank, name)
            let reopened = try PDFEditingDocument(data: bytes)
            try await reopened.apply([.init(page: 1, action: .comment(index: 0, text: "新标签"))], expected: reopened.revision)
            let revised = await reopened.data
            let after = try await pixels(revised)
            if name == "Custom" || name == "Signature" {
                XCTAssertNotEqual(before, after, name)
                XCTAssertNotEqual(after, blank, name)
            } else {
                XCTAssertEqual(before, after, name)
            }
            let updated = try await PDFReadingDocument(data: revised).annotations(1).first
            XCTAssertEqual(updated?.identifier, item?.identifier)
            XCTAssertEqual(updated?.contents, "新标签")
            await reopened.undo()
            let undone = await reopened.data
            XCTAssertEqual(undone, bytes)
        }
    }

    @MainActor func testProfileImageMatteAndPackedSamples() async throws {
        let icc = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData()) as Data
        let hex = icc.map { String(format: "%02X", $0) }.joined()
        func sample(_ bytes: String, bits: Int = 8, cmyk: Bool = false, mask: String = "/SMask 11 0 R",
                    matte: String = "", range: String = "", alpha: String = "8080") -> Data {
            let space = cmyk ? "/DeviceCMYK" : "[/ICCBased 12 0 R]"
            func stream(_ fields: String, _ bytes: String) -> String {
                "<< \(fields) /Filter /ASCIIHexDecode /Length \(bytes.count + 1) >>\nstream\n\(bytes)>\nendstream"
            }
            let info = "/Type /XObject /Subtype /Image /Width 2 /Height 1"
            return fixture("q 48 0 0 32 16 22 cm /P Do Q", annotation: "/Resources << /XObject << /P 10 0 R >> >>",
                extraObjects: [
                    stream("\(info) /ColorSpace \(space) /BitsPerComponent \(bits) \(mask)", bytes),
                    stream(mask == "/Mask 11 0 R" ? "\(info) /ImageMask true" :
                        "\(info) /ColorSpace /DeviceGray /BitsPerComponent 8 \(matte)", alpha),
                    stream("/N 3 \(range)", hex)
                ])
        }
        func pixels(_ data: Data) throws -> [UInt8] {
            let page = try program(data)
            return try XCTUnwrap(page.resources.images.values.first).bytes
        }
        let white = "/Matte [1 1 1]"
        let rgb = sample("FF7F7F7F7FFF", matte: white)
        let expected: [UInt8] = [128,0,0,128, 0,0,128,128]
        XCTAssertEqual(try pixels(rgb), expected)
        XCTAssertEqual(try pixels(sample("FFFF7F7F7F7F7F7F7F7FFFFF", bits: 16, matte: white)), expected)
        XCTAssertEqual(try pixels(sample("FF7F7F7F7FFF", matte: white, alpha: "0080")), [0,0,0,0, 0,0,128,128])
        XCTAssertEqual(try pixels(sample("F0000F", bits: 4, mask: "/Mask [15 15 0 0 0 0] /Decode [1 0 1 0 1 0]")),
                       [0,0,0,0, 255,255,0,255])
        for (bits, hex) in [(1, "84"), (2, "C030")] {
            XCTAssertEqual(try pixels(sample(hex, bits: bits)), expected)
            XCTAssertEqual(try pixels(sample(hex, bits: bits, mask: "/Mask 11 0 R", alpha: "40")),
                           [255,0,0,255, 0,0,0,0])
        }
        let range = "/Range [.25 .75 .25 .75 .25 .75]"
        let bounded = sample("FF7F7F7F7FFF", matte: "/Matte [.75 .75 .75]", range: range)
        XCTAssertEqual(try pixels(bounded), [96,32,32,128, 32,32,96,128])
        let cyan = sample("8000007F0080007F", cmyk: true, matte: "/Matte [0 0 0 1]")
        let reference = sample("FF00000000FF0000", cmyk: true)
        XCTAssertEqual(try pixels(cyan), try pixels(reference))
        XCTAssertNotEqual(try pixels(cyan), try pixels(sample("8000007F0080007F", cmyk: true)))
        XCTAssertThrowsError(try program(sample("FF7F7F7F7FFF", matte: white, range: range)))
        XCTAssertThrowsError(try program(sample("8000007F0080007F", cmyk: true, matte: white)))
        XCTAssertThrowsError(try program(sample("FF00", bits: 4)))
        for (name, source) in [("icc", rgb), ("cmyk", cyan)] {
            let editor = try PDFEditingDocument(data: source)
            let items = try await editor.pageImages(page: 1)
            try await editor.updatePageImage(XCTUnwrap(items.first), offset: CGSize(width: 4, height: 3))
            let moved = await editor.data
            XCTAssertEqual(try pixels(moved), try pixels(source))
            let image = try await PDFMetalDocument(data: moved).pageImage(page: 1, width: 240)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            let i = (30 * 3 * 240 + 24 * 3) * 4
            let color = try pixels(source)
            XCTAssertEqual([bytes[i + 2], bytes[i + 1], bytes[i]], color.prefix(3).map { $0 + 127 })
            // Viewer +3 down moves the lower edge from PDF y=22 to y=19.
            let clean = try PDFRedactedCopy(source: moved, pageCount: 1,
                regions: [1: [CGRect(x: 18, y: 17, width: 52, height: 36)]], style: .erase).data
            XCTAssertTrue(try program(clean).resources.images.isEmpty)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try moved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("profile-\(name).pdf"))
                try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("profile-\(name)-clean.pdf"))
            }
        }
    }

    @MainActor func testExplicitImageMaskAndMatte() async throws {
        func sample(_ key: String, _ mask: String, _ hex: String, width: Int = 4, gray: Bool = false) -> Data {
            fixture("q 48 0 0 32 16 22 cm /P Do Q", annotation: "/Resources << /XObject << /P 10 0 R >> >>",
                    extraObjects: ["""
                << /Type /XObject /Subtype /Image /Width 2 /Height 1 /ColorSpace /\(gray ? "DeviceGray" : "DeviceRGB")
                /BitsPerComponent 8 \(key) 11 0 R /Filter /ASCIIHexDecode /Length \(gray ? 5 : 13) >>
                stream
                \(gray ? "7FFF" : "FF7F7F7F7FFF")>
                endstream
                """, """
                << /Type /XObject /Subtype /Image /Width \(width) /Height 1 \(mask)
                /Filter /ASCIIHexDecode /Length \(hex.count + 1) >>
                stream
                \(hex)>
                endstream
                """])
        }
        func pixels(_ data: Data) throws -> [UInt8] {
            try XCTUnwrap(program(data).resources.images.values.first).bytes
        }
        let hard = "/ImageMask true"
        let soft = "/ColorSpace /DeviceGray /BitsPerComponent 8"
        let source = sample("/Mask", hard, "60")
        let expected: [UInt8] = [255,127,127,255, 0,0,0,0, 0,0,0,0, 127,127,255,255]
        XCTAssertEqual(try pixels(source), expected)
        XCTAssertEqual(try pixels(sample("/Mask", hard + " /Decode [1 0]", "9F")), expected)
        XCTAssertEqual(try pixels(sample("/Mask", hard, "00", width: 1)), [255,127,127,255, 127,127,255,255])
        let smooth = sample("/Interpolate true /Mask", hard, "00")
        XCTAssertEqual(try pixels(smooth), [255,127,127,255, 223,127,159,255, 159,127,223,255, 127,127,255,255])
        let grayData = sample("/SMask", soft + " /Matte [1]", "8080", width: 2, gray: true)
        XCTAssertEqual(try pixels(grayData), [0,0,0,128, 128,128,128,128])
        let matte = sample("/SMask", soft + " /Matte [1 1 1]", "8080", width: 2)
        XCTAssertEqual(try pixels(matte), [128,0,0,128, 0,0,128,128])
        XCTAssertEqual(try pixels(sample("/Mask [0 255 0 255 0 255] /SMask", soft, "FF00", width: 2)),
                       [255,127,127,255, 0,0,0,0])
        XCTAssertThrowsError(try program(sample("/Mask", soft, "FF00", width: 2)))
        XCTAssertThrowsError(try program(sample("/Mask", hard + " /BitsPerComponent 2", "00")))
        XCTAssertThrowsError(try program(sample("/Mask", hard, "00", width: 9)))
        XCTAssertThrowsError(try program(sample("/SMask", soft + " /Matte [1 1 1]", "80808080")))
        let editor = try PDFEditingDocument(data: source)
        let images = try await editor.pageImages(page: 1)
        try await editor.updatePageImage(XCTUnwrap(images.first), offset: CGSize(width: 4, height: 3))
        let moved = await editor.data
        XCTAssertEqual(try pixels(moved), expected)
        let clean = try PDFRedactedCopy(source: source, pageCount: 1,
            regions: [1: [CGRect(x: 14, y: 20, width: 52, height: 36)]], style: .erase).data
        XCTAssertTrue(try program(clean).resources.images.isEmpty)
        XCTAssertNil(clean.range(of: Data("FF7F7F7F7FFF".utf8)))
        for (name, data) in [("explicit", moved), ("matte", matte), ("clean", clean)] {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            let i = (30 * 3 * 240 + 32 * 3) * 4
            let rgb = [bytes[i + 2], bytes[i + 1], bytes[i]]
            XCTAssertEqual(rgb, name == "matte" ? [127,127,255] : [255,255,255], name)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mask-\(name).pdf"))
            }
        }
    }

    func testGrayscaleSoftMaskAndDecode() throws {
        func masked(_ extra: String) throws -> PageProgram {
            try program(fixture("/Im Do", mask: "/SMask 10 0 R", rgb: true, extraObjects: ["""
                << /Type /XObject /Subtype /Image /Width 2 /Height 1 /ColorSpace /DeviceGray
                /BitsPerComponent 8 /Filter /ASCIIHexDecode /Length 5 \(extra) >>
                stream
                00FF>
                endstream
                """]))
        }
        XCTAssertEqual(try masked("").resources.images.values.first?.bytes, [0, 0, 0, 0, 171, 205, 239, 255])
        XCTAssertEqual(try masked("/Decode [1 0]").resources.images.values.first?.bytes, [18, 52, 86, 255, 0, 0, 0, 0])
        XCTAssertEqual(try masked("/Matte [0 0 0]").resources.images.values.first?.bytes,
                       [0, 0, 0, 0, 171, 205, 239, 255])
        XCTAssertThrowsError(try masked("/Matte [0 0]"))
        XCTAssertThrowsError(try masked("/Matte [0 0 2]"))
        XCTAssertThrowsError(try masked("/SMask 10 0 R"))
    }

    func testPlatformBGRAPixelsPreserveAlphaAndRowOrder() throws {
        let data = Data([0, 0, 128, 128, 0, 0, 0, 0, 255, 0, 0, 255, 0, 0, 0, 0])
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
        let image = try XCTUnwrap(CGImage(width: 1, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 8, space: space, bitmapInfo: info, provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let (rgb, alpha) = try PDFPlatformImage.pixels(image).unassociatedSamples()
        XCTAssertEqual(rgb, [255, 0, 0, 0, 0, 255])
        XCTAssertEqual(alpha, [128, 255])
    }

    @MainActor func testTransparentImageStampAndTintedSignature() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try XCTUnwrap(context.makeImage())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        // 16 × 8 PNG, opaque blue left half and transparent right half.
        try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAABAAAAAICAYAAADwdn+XAAAAFklEQVR4nGNgYPj/Hz8mCEYNGPoGAAAAj3+B7iugUgAAAABJRU5ErkJggg==")).write(to: url)
        let imported = try ViewerModel.imageAction(url, pageSize: CGSize(width: 80, height: 60), signature: true)
        guard case .imageStamp(let frame, let stamp, true, 0) = imported else { return XCTFail("image import") }
        XCTAssertEqual(frame, Rect2D(x: 24, y: 22, width: 32, height: 16))
        try Data("broken".utf8).write(to: url)
        XCTAssertThrowsError(try ViewerModel.imageAction(url, pageSize: frame.size.platform, signature: false))
        let signature = try PDFStampImage(image, tint: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5))
        let data = fixture("0 1 0 rg 8 10 80 60 re f")
        let box = CGRect(x: 20, y: 10, width: 40, height: 40)
        for angle in [0, 90, 180, 270] {
            let editor = try PDFEditingDocument(data: data)
            let action = PDFPageEdit.imageStamp(in: box, image: stamp, signature: false, rotation: angle)
            try await editor.apply([.init(page: 1, action: action)], expected: editor.revision)
            let saved = await editor.data
            XCTAssertTrue(saved.starts(with: data))
            let marks = try await PDFReadingDocument(data: saved).annotations(1)
            XCTAssertEqual(marks.map(\.bounds), [box])
            let tile = try await PDFMetalDocument(data: saved).render(page: 1, pixels: CGSize(width: 80, height: 60))
            let dx = [10, 0, -10, 0][angle / 90]
            let dy = [0, -10, 0, 10][angle / 90]
            func pixel(_ direction: Int) -> [UInt8] {
                var bytes = [UInt8](repeating: 0, count: 4)
                let region = MTLRegionMake2D(40 + dx * direction, 30 + dy * direction, 1, 1)
                tile.texture.getBytes(&bytes, bytesPerRow: 4, from: region, mipmapLevel: 0)
                return bytes
            }
            XCTAssertEqual(pixel(-1), [255, 0, 0, 255], "angle \(angle)")
            XCTAssertEqual(pixel(1), [0, 255, 0, 255], "angle \(angle)")
            try await editor.apply([.init(page: 1, action: .move(index: 0, by: CGSize(width: 3, height: 2)))],
                                   expected: editor.revision)
            let moved = try await PDFReadingDocument(data: editor.data).annotations(1)
            XCTAssertEqual(moved.map(\.bounds), [box.offsetBy(dx: 3, dy: 2)])
        }
        let mark = PDFSnapshotAnnotation(page: 1, name: "signed", bounds: box, contents: "签名", author: "作者",
            modified: nil, opacity: 1, action: .imageStamp(in: box, image: signature, signature: true, rotation: 0))
        let signed = try PDFEditingDocument.snapshotting(data, removing: [:], adding: [mark])
        let samples = try XCTUnwrap(program(signed).resources.images.values.first?.bytes)
        XCTAssertEqual(Array(samples.prefix(4)), [128, 0, 0, 128])
        XCTAssertEqual(Array(samples.suffix(4)), [0, 0, 0, 0])
        let removed = try PDFEditingDocument.snapshotting(signed, removing: ["signed": 1], adding: [])
        XCTAssertTrue(try program(removed).resources.images.isEmpty)
    }

    @MainActor func testStyledSnapshotGeometryAndAppearance() async throws {
        let data = fixture("", rotation: 90, second: "")
        let points = [Point2D(x: 20, y: 20), Point2D(x: 40, y: 50), Point2D(x: 60, y: 20)]
        let path: [GraphicsCore.PathElement2D] = [.move(points[0]), .quad(Point2D(x: 20, y: 42), points[1]),
                                                  .line(points[2]), .close]
        let hatch: [GraphicsCore.PathElement2D] = [.move(Point2D(x: 10, y: 29)), .line(Point2D(x: 72, y: 29))]
        let polygon = PDFPageEdit.polyline(points: points, closed: true, width: 2, color: .yellow)
        let drawing = try PDFSnapshotDrawing(action: polygon, path: path, stroke: true,
            fill: .init(red: 0, green: 1, blue: 0), fillOpacity: 0.4, dashes: [4, 3], cloud: 2, pattern: hatch)
        let line = PDFPageEdit.line(from: points[0], to: points[2], arrow: true, width: 2, color: .yellow)
        let shaft: [GraphicsCore.PathElement2D] = [.move(points[0]), .line(points[2])]
        let heads = [points[0], points[2]].map { point in
            let ellipse = PathBuffer2D()
            ellipse.ellipse(Rect2D(x: point.x - 2, y: point.y - 2, width: 4, height: 4))
            return ellipse.elements
        }
        let arrow = try PDFSnapshotDrawing(action: line, path: shaft, heads: heads, stroke: true)
        XCTAssertThrowsError(try PDFSnapshotDrawing(action: line, path: shaft, stroke: true, fill: .yellow))
        XCTAssertThrowsError(try PDFSnapshotDrawing(action: polygon, path: path, stroke: true, dashes: [0]))
        let marks = [drawing, arrow].enumerated().map { index, graphic in
            PDFSnapshotAnnotation(page: 1, name: "shape-\(index)", bounds: CGRect(x: 15, y: 15, width: 50, height: 40),
                contents: "图形", author: "作者", modified: nil, opacity: 0.7, drawing: graphic)
        }
        let saved = try PDFEditingDocument.snapshotting(data, removing: [:], adding: marks)
        let payload = String(decoding: saved.dropFirst(data.count), as: UTF8.self)
            .replacingOccurrences(of: ".000000", with: "")
        for field in ["/Vertices [20 20 40 50 60 20]", "/LE [/ClosedArrow /ClosedArrow]", "/L [20 20 60 20]",
                      "/IC [0 1 0]", "/S /D /D [4 3]", "/BE << /S /C /I 2", "W n /Hatch gs", "40 50 c"] {
            XCTAssertTrue(payload.contains(field), field)
        }
        let items = try await PDFReadingDocument(data: saved).annotations(1)
        XCTAssertEqual(items.map(\.identifier), ["shape-0", "shape-1"])
        let editor = try PDFEditingDocument(data: saved)
        let moves = items.map { PDFEdit(page: 1, action: .move(index: $0.id, by: CGSize(width: 2, height: 3))) }
        try await editor.apply(moves, expected: editor.revision)
        let moved = await editor.data
        let updated = try await PDFReadingDocument(data: moved).annotations(1)
        XCTAssertEqual(updated.map(\.bounds), items.map { $0.bounds.offsetBy(dx: 2, dy: 3) })
        _ = try await PDFMetalDocument(data: moved).render(page: 1, pixels: CGSize(width: 120, height: 160))
    }

    func testDetachedStampImportsOnlyVerifiedUnfilteredFontLengths() throws {
        let box = CGRect(x: 20, y: 20, width: 30, height: 15)
        let stamp = try PDFVectorStamp(name: "Custom", label: "Signed", color: .red)
        let mark = PDFSnapshotAnnotation(page: 1, name: "stamp", bounds: box, contents: "Signed", author: "A",
            modified: nil, opacity: 1, action: .vectorStamp(in: box, stamp: stamp))
        func importing(_ fields: String, key: String = "FontFile2", retained: Bool = false) throws -> Data {
            let source = fixture("", annotation: "/Annots [<< /Subtype /Stamp /Rect [20 20 50 35] /AP << /N 10 0 R >> >>]",
                extraObjects: [
                    "<< /Type /XObject /Subtype /Form /BBox [0 0 30 15] /Resources << /Font << /F << /FontDescriptor << /\(key) 11 0 R >> >> >> >> /Length 3 >>\nstream\nq Q\nendstream",
                    "<< \(fields) >>\nstream\nfont\n\nendstream"
                ])
            if retained {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let catalog = try XCTUnwrap(PDFCatalogSource(url: url, data: source))
                var record: PDFCatalogAnnotation?
                try catalog.forEachAnnotation(on: 1) { item, _ in record = item }
                let update = PDFNativeSnapshot(page: 1, original: try XCTUnwrap(record), identifier: "kept")
                let result = try PDFEditingDocument.snapshotting(source, removing: [:], adding: [], native: [update])
                XCTAssertTrue(result.starts(with: source))
                return Data(result.dropFirst(source.count))
            }
            return try PDFEditingDocument.snapshotting(fixture(""), removing: [:], adding: [mark],
                stampSource: (source, ["stamp": (1, 0)]))
        }
        let saved = try importing("/Length1 4")
        XCTAssertTrue(String(decoding: saved, as: UTF8.self).contains("/Length 4 /Length1 4"))
        let retained = try importing("/Length1 4", retained: true)
        XCTAssertTrue(String(decoding: retained, as: UTF8.self).contains("/Length 4 /Length1 4"))
        XCTAssertThrowsError(try importing("/Length1 3", retained: true))
        XCTAssertThrowsError(try importing("/Length1 3"))
        XCTAssertThrowsError(try importing("/Length1 4 /Filter /FlateDecode"))
        XCTAssertThrowsError(try importing("/Length1 4", key: "Other"))
    }

    @MainActor func testNativeSnapshotRetainsArtworkAndRejectsStaleOrLinkedEntries() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        func records(_ bytes: Data) throws -> [PDFCatalogAnnotation] {
            try bytes.write(to: file, options: .atomic)
            var marks = [PDFCatalogAnnotation]()
            try XCTUnwrap(PDFCatalogSource(url: file)).forEachAnnotation(on: 1) { record, _ in marks.append(record) }
            return marks
        }
        let data = fixture("", rotation: 90, form: "0 0 1 rg 0 0 10 10 re f", annotation: """
            /Annots [
            << /Subtype /Stamp /NM (dup) /Name /Custom /Contents (blue) /T (A) /Rect [15 17 30 32] /AP << /N 5 0 R >> >>
            << /Subtype /Text /NM (dup) /Rect [44 16 60 32] /Contents (delete) >>
            << /Subtype /Text /Rect [45 36 61 52] /Contents (keep) >>
            << /Subtype /Link /Rect [10 12 19 14] /Border [0 0 0] /Dest [3 0 R /Fit] >>]
            """)
        let original = try records(data)
        XCTAssertEqual(original.map(\.identity), ["index:0", "index:1", "index:2"])
        let box = CGRect(x: 22, y: 24, width: 30, height: 12)
        let resized = PDFNativeSnapshot(page: 1, original: original[0], identifier: "resize", stampBounds: box)
        let expanded = try PDFEditingDocument.snapshotting(data, removing: [:], adding: [], native: [resized])
        XCTAssertEqual(try records(expanded).first?.bounds, box)
        XCTAssertTrue(String(decoding: expanded.dropFirst(data.count), as: UTF8.self).contains("5 0 R"))
        let ink = fixture("", annotation: """
            /Annots [<< /Subtype /Ink /F 4 /Rect [10 14 45 42] /InkList [[12 16 38 32]] >>]
            """)
        var stroke = PDFSnapshotAnnotation(page: 1, name: "edited", bounds: box, contents: "red", author: "A",
            modified: nil, opacity: 1, action: .ink(paths: [[CGPoint(x: 25, y: 26), CGPoint(x: 49, y: 32)]],
                                                  width: 3, color: .red))
        stroke.explicitName = "edited-ink"
        stroke.omitAuthor = true
        let previous = try XCTUnwrap(records(ink).first)
        let change = PDFNativeSnapshot(original: previous, redrawing: stroke)
        let redrawn = try PDFEditingDocument.snapshotting(ink, removing: [:], adding: [], native: [change])
        let resultInk = try records(redrawn)
        XCTAssertEqual(resultInk.map(\.bounds), [box])
        XCTAssertEqual(resultInk.first?.name, "edited-ink")
        XCTAssertNil(resultInk.first?.author)
        XCTAssertEqual(resultInk.first?.flags, 4)
        XCTAssertTrue(String(decoding: redrawn.dropFirst(ink.count), as: UTF8.self).contains("/W 3"))
        let mismatch = PDFNativeSnapshot(original: original[0], redrawing: stroke)
        XCTAssertThrowsError(try PDFEditingDocument.snapshotting(data, removing: [:], adding: [], native: [mismatch]))
        let update = PDFNativeSnapshot(page: 1, original: original[0], identifier: "native",
            delta: CGSize(width: 3, height: 4), comment: "书签", author: "作者")
        let delete = PDFNativeSnapshot(page: 1, original: original[1], identifier: nil)
        let saved = try PDFEditingDocument.snapshotting(data, removing: [:], adding: [], native: [update, delete])
        XCTAssertTrue(saved.starts(with: data))
        let reader = try PDFReadingDocument(data: saved)
        let result = try await reader.annotations(1)
        let geometry = try await reader.geometry(1)
        XCTAssertEqual(result.map(\.contents), ["书签", "keep", nil])
        XCTAssertEqual(result[0].identifier, "native")
        XCTAssertEqual(result[0].author, "作者")
        XCTAssertEqual(result[0].bounds, CGRect(x: 18, y: 21, width: 15, height: 15).applying(geometry.userToPage))
        XCTAssertEqual(result[2].link, .page(1))
        let page = try await PDFMetalDocument(data: saved).render(page: 1, pixels: geometry.size)
        var pixel = [UInt8](repeating: 0, count: 4)
        let center = result[0].bounds
        page.texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(Int(center.midX), Int(center.midY), 1, 1),
                              mipmapLevel: 0)
        XCTAssertEqual(pixel, [255, 0, 0, 255])
        XCTAssertThrowsError(try PDFEditingDocument.snapshotting(saved, removing: [:], adding: [], native: [update]))
        XCTAssertThrowsError(try PDFEditingDocument.snapshotting(data, removing: [:], adding: [], native: [delete, delete]))
        let collision = PDFNativeSnapshot(page: 1, original: original[2], identifier: "dup")
        XCTAssertThrowsError(try PDFEditingDocument.snapshotting(data, removing: [:], adding: [], native: [collision]))
        let linked = fixture("", annotation: "/Annots [10 0 R 11 0 R]", extraObjects: [
            "<< /Subtype /Text /Contents (parent) /Rect [14 16 28 30] >>",
            "<< /Subtype /Text /Contents (reply) /Rect [30 32 44 46] /IRT 10 0 R >>"
        ])
        let parent = try XCTUnwrap(records(linked).first)
        XCTAssertThrowsError(try PDFEditingDocument.snapshotting(linked, removing: [:], adding: [],
            native: [.init(page: 1, original: parent, identifier: nil)])) { error in
                XCTAssertTrue(error is PDFNativeSnapshot.LinkedAnnotation)
            }
    }

    @MainActor func testNestedDiscussionSurvivesEditsAndDeletion() async throws {
        let data = fixture("", rotation: 90, annotation: "/Annots [<< /Subtype /Text /Rect [20 30 38 48] /Contents (Root) >>]")
        let editor = try PDFEditingDocument(data: data)
        try await editor.apply([.init(page: 1, action: .reply(index: 0, text: "答复", author: "A"))],
                               expected: editor.revision)
        let reopened = try await PDFEditingDocument(data: editor.data)
        try await reopened.apply([
            .init(page: 1, action: .reply(index: 1, text: "Nested", author: "B")),
            .init(page: 1, action: .comment(index: 0, text: "Updated")),
            .init(page: 1, action: .move(index: 1, by: CGSize(width: -2, height: 1)))
        ], expected: reopened.revision)
        let saved = await reopened.data
        _ = try await PDFMetalDocument(data: saved).render(page: 1, pixels: CGSize(width: 60, height: 80))
        let thread = try await PDFReadingDocument(data: saved).annotations(1)
        XCTAssertEqual(thread.map(\.id), [0, 1, 3])
        XCTAssertEqual(thread.map(\.contents), ["Updated", "答复", "Nested"])
        XCTAssertEqual(thread.map(\.replyTo), [nil, 0, 1])
        XCTAssertEqual(thread.map(\.author).compactMap { $0 }, ["A", "B"])
        XCTAssertEqual(thread.compactMap(\.popupBounds).count, 2)
        let merged = try PDFEditingDocument.merging([("A", fixture("")), ("B", saved)])
        let imported = try await PDFReadingDocument(data: merged).annotations(2)
        XCTAssertEqual(imported.map(\.replyTo), thread.map(\.replyTo))
        XCTAssertEqual(imported.map(\.popupBounds), thread.map(\.popupBounds))
        try await reopened.apply([.init(page: 1, action: .remove(index: 0))], expected: reopened.revision)
        let orphans = try await PDFReadingDocument(data: reopened.data).annotations(1)
        XCTAssertEqual(orphans.map(\.replyTo), [nil, 0])
        XCTAssertEqual(orphans.compactMap(\.popupBounds).count, 2)
        try await reopened.apply([.init(page: 1, action: .remove(index: 0))], expected: reopened.revision)
        let remaining = try await PDFReadingDocument(data: reopened.data).annotations(1)
        XCTAssertEqual(remaining.map(\.id), [0])
        XCTAssertNil(remaining.first?.replyTo)
        XCTAssertNotNil(remaining.first?.popupBounds)
    }

    @MainActor func testDiscussionIsolatedWhenTwoPagesShareAnnotations() async throws {
        let list = "/Annots [12 0 R 13 0 R 14 0 R]"
        let data = fixture("", annotation: list, second: "", secondAnnotation: list, extraObjects: [
            "<< /Subtype /Text /Rect [10 12 25 27] /Contents (Root) /Popup 13 0 R >>",
            "<< /Subtype /Popup /Parent 12 0 R /Rect [30 40 64 66] >>",
            "<< /Subtype /Text /IRT 12 0 R /Contents (Reply) /Rect [30 32 44 46] >>"
        ])
        let editor = try PDFEditingDocument(data: data)
        try await editor.apply([.init(page: 1, action: .comment(index: 0, text: "New"))], expected: editor.revision)
        let reader = try await PDFReadingDocument(data: editor.data)
        for page in 1...2 {
            let items = try await reader.annotations(page)
            XCTAssertEqual(items.map(\.contents), [page == 1 ? "New" : "Root", "Reply"])
            XCTAssertNotNil(items.first?.popupBounds)
            XCTAssertEqual(items.last?.replyTo, 0)
        }
    }

    @MainActor func testRejectBrokenOrProtectedDiscussionAtomically() async throws {
        for (root, child) in [("/Popup 11 0 R", "/Subtype /Popup /Parent 11 0 R"),
                              ("/IRT 11 0 R", "/Subtype /Text /IRT 10 0 R"),
                              ("", "/Subtype /Text /IRT 10 0 R /F 128"),
                              ("", "/Subtype /Text /IRT 10 0 R /RT /Group")] {
            let data = fixture("", annotation: "/Annots [10 0 R 11 0 R]", extraObjects: [
                "<< /Subtype /Text /Rect [10 12 25 27] \(root) >>", "<< \(child) /Rect [30 32 44 46] >>"
            ])
            let editor = try PDFEditingDocument(data: data)
            do {
                try await editor.apply([.init(page: 1, action: .rotate(quarterTurns: 1)), .init(page: 1, action: .remove(index: 0))],
                                       expected: editor.revision)
                XCTFail("unsafe deletion")
            } catch is PDFNativeSnapshot.LinkedAnnotation {}
            let saved = await editor.data
            XCTAssertEqual(saved, data)
        }
    }

    func testMergeRemovesObsoleteReviewObjectsAndKeepsLiveState() throws {
        let data = fixture("", annotation: "/Annots [10 0 R 11 0 R 12 0 R]", extraObjects: [
            "<< /Subtype /Text /Contents (parent) /Rect [14 16 28 30] >>",
            "<< /Subtype /Text /Rect [0 0 1 1] /IRT 10 0 R /StateModel (Review) /State (Completed) /T (OLD-REVIEWER) >>",
            "<< /Subtype /Text /Rect [0 0 1 1] /IRT 11 0 R /StateModel (Review) /State (None) >>"
        ])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        func records(_ bytes: Data) throws -> [PDFCatalogAnnotation] {
            try bytes.write(to: url, options: .atomic)
            var marks = [PDFCatalogAnnotation]()
            try XCTUnwrap(PDFCatalogSource(url: url)).forEachAnnotation(on: 1) { record, _ in marks.append(record) }
            return marks
        }
        let mark = try XCTUnwrap(records(data).first)
        XCTAssertEqual(mark.review?.completed, false)
        let state = PDFCatalogAnnotation.Review(completed: true, author: "审阅者", date: Date(timeIntervalSince1970: 1_797_000_000))
        let saved = try PDFEditingDocument.snapshotting(data, removing: [:], adding: [],
            native: [.init(page: 1, original: mark, identifier: "reviewed")], reviews: ["reviewed": state])
        let merged = try PDFEditingDocument.merging([("A", saved), ("B", fixture(""))])
        XCTAssertNil(merged.range(of: Data("OLD-REVIEWER".utf8)))
        let result = try records(merged)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.review, state)
        let removed = try PDFEditingDocument.snapshotting(merged, removing: ["reviewed": 1], adding: [], reviews: [:])
        XCTAssertTrue(try records(removed).isEmpty)
    }

    @MainActor func testSnapshotReplacementPreservesPendingAndUnrelatedEntries() async throws {
        let data = fixture("", rotation: 90, annotation: """
            /Annots [<< /Subtype /Text /NM (pending) /Rect [12 12 28 28] /Contents (Waiting) >>
                     << /Subtype /Link /NM (link) /Rect [40 12 62 20] /Dest [10 0 R /Fit] >>
                     << /Subtype /Text /NM (remove) /Rect [30 20 46 36] /Contents (Old) >>]
            """, second: "")
        let bounds = CGRect(x: 20, y: 22, width: 42, height: 15)
        let action = try PDFSnapshotAnnotation.markup(.highlight, points: [
            CGPoint(x: 20, y: 37), CGPoint(x: 62, y: 37), CGPoint(x: 20, y: 22), CGPoint(x: 62, y: 22)
        ], color: .yellow)
        let mark = PDFSnapshotAnnotation(page: 1, name: "remove", bounds: bounds, contents: "新批注", author: "作者",
            modified: Date(timeIntervalSince1970: 0), opacity: 0.32, action: action)
        let result = try PDFEditingDocument.snapshotting(data, removing: ["remove": 1], adding: [mark])
        XCTAssertTrue(result.starts(with: data))
        let reader = try PDFReadingDocument(data: result)
        let items = try await reader.annotations(1)
        let geometry = try await reader.geometry(1)
        XCTAssertEqual(items.map(\.identifier), ["pending", "link", "remove"])
        XCTAssertEqual(items.map(\.contents), ["Waiting", nil, "新批注"])
        XCTAssertEqual(items[1].link, .page(2))
        XCTAssertEqual(items[2].author, "作者")
        XCTAssertEqual(items[2].bounds, bounds.applying(geometry.userToPage))
        XCTAssertTrue(String(decoding: result.dropFirst(data.count), as: UTF8.self).contains("D:19700101000000Z"))
        _ = try await PDFMetalDocument(data: result).render(page: 1, pixels: CGSize(width: 120, height: 160))
        let deleted = try PDFEditingDocument.snapshotting(result, removing: ["remove": 1], adding: [])
        let kept = try await PDFReadingDocument(data: deleted).annotations(1)
        XCTAssertEqual(kept.map(\.identifier), ["pending", "link"])
        XCTAssertThrowsError(try PDFEditingDocument.snapshotting(data, removing: [:], adding: [mark]))
        XCTAssertThrowsError(try PDFEditingDocument.snapshotting(data, removing: ["remove": 1], adding: [mark, mark]))
        for id in ["link", "missing", "remove"] {
            XCTAssertThrowsError(try PDFEditingDocument.snapshotting(data, removing: [id: id == "remove" ? 2 : 1], adding: []))
        }
    }

    func testSnapshotRefusesLockedAndReferencedAnnotations() throws {
        for entries in ["<< /Subtype /Text /NM (a) /Rect [8 10 28 30] /F 128 >>",
                        "10 0 R << /Subtype /Text /Rect [8 10 28 30] /IRT 10 0 R >>",
                        "10 0 R 10 0 R"] {
            let data = fixture("", annotation: "/Annots [\(entries)]",
                               extraObjects: ["<< /Subtype /Text /NM (a) /Rect [8 10 28 30] >>"])
            XCTAssertThrowsError(try PDFEditingDocument.snapshotting(data, removing: ["a": 1], adding: []))
        }
    }

    @MainActor func testEditCollapsedOutlineWithoutLosingDestinations() async throws {
        let data = fixture("", second: "", catalog: "/Outlines 12 0 R /Dests << /there [10 0 R /FitH 27] >>",
            extraObjects: [
                "<< /Type /Outlines /First 13 0 R /Last 15 0 R /Count 2 >>",
                "<< /Title (One) /First 14 0 R /Last 14 0 R /Next 15 0 R /Parent 12 0 R /Count -1 /Dest /there >>",
                "<< /Title (Child) /Parent 13 0 R /A << /S /GoTo /D [3 0 R /FitR 8 10 52 60] >> /F 2 >>",
                "<< /Title (Two) /Parent 12 0 R /Prev 13 0 R /Dest [10 0 R /Fit] >>"
            ])
        let nested = try PDFEditingDocument.editingOutline(data, edit: .move(path: [1], expected: "Two", direction: .indent))
        let suffix = String(decoding: nested.dropFirst(data.count), as: UTF8.self)
        XCTAssertTrue(suffix.contains("/Count -2"))
        XCTAssertTrue(suffix.contains("/Count 1"))
        XCTAssertTrue(suffix.contains("/Dest /there"))
        XCTAssertTrue(suffix.contains("/FitR 8 10 52 60"))
        XCTAssertTrue(suffix.contains("/F 2"))
        let sorted = try PDFEditingDocument.editingOutline(nested, edit: .move(path: [0, 1], expected: "Two", direction: .up))
        let changed = try PDFEditingDocument.editingOutline(sorted, edit: .rename(path: [0], expected: "One", title: "  目录 🐈 "))
        let entries = try await PDFReadingDocument(data: changed).outline()
        XCTAssertEqual(entries.map(\.level), [0, 1, 1])
        XCTAssertEqual(entries.map(\.title), ["目录 🐈", "Two", "Child"])
        XCTAssertEqual(entries.map(\.link), [.page(2), .page(2), .page(1)])
        let deleted = try PDFEditingDocument.editingOutline(changed, edit: .delete(path: [0], expected: "目录 🐈"))
        let empty = try await PDFReadingDocument(data: deleted).outline()
        XCTAssertTrue(empty.isEmpty)
        for edit in [PDFOutlineEdit.relocate(path: [0], expected: "One", parent: [0, 0], index: 0),
                     .delete(path: [0], expected: "stale"), .rename(path: [0], expected: "One", title: "a\nb"),
                     .add(title: "bad", page: .min, after: nil), .add(title: "bad", page: 1, after: []),
                     .retarget(path: [0], expected: "One", page: 1, point: .zero)] {
            XCTAssertThrowsError(try PDFEditingDocument.editingOutline(data, edit: edit))
        }
        let cycle = fixture("", catalog: "/Outlines << /First 10 0 R >>", extraObjects: ["<< /Title (A) /Next 10 0 R >>"])
        XCTAssertThrowsError(try PDFEditingDocument.editingOutline(cycle, edit: .delete(path: [0], expected: "A")))
    }

    @MainActor func testPromoteInlineOutlineAndRetargetAction() async throws {
        let data = fixture("", rotation: 90, second: "", catalog: """
            /Outlines << /First << /Title (A) /Dest [10 0 R /Fit]
                /Next << /Title (B) /A << /S /GoTo /D [10 0 R /FitH null] >> >> >> >>
            """)
        let moved = try PDFEditingDocument.editingOutline(data, edit: .move(path: [0], expected: "A", direction: .down))
        let retargeted = try PDFEditingDocument.editingOutline(moved,
            edit: .retarget(path: [0], expected: "B", page: 1, point: nil))
        let entries = try await PDFReadingDocument(data: retargeted).outline()
        XCTAssertEqual(entries.map(\.title), ["B", "A"])
        XCTAssertEqual(entries.map(\.link), [.page(1), .page(2)])
        let tail = String(decoding: retargeted.dropFirst(moved.count), as: UTF8.self)
        XCTAssertTrue(tail.contains("/XYZ 8.000000 10.000000 null"))
        XCTAssertFalse(tail.contains("/GoTo"))
    }

    @MainActor func testOutlineAndNamedLinks() async throws {
        let data = fixture("",annotation:"/Annots [<< /Subtype /Link /Dest <410042> /Rect [12 12 44 44] >>]",
            second:"",catalog:"""
                /Names << /Dests << /Kids [<< /Names [<410042> << /D [10 0 R /Fit] >>] >>] >> >>
                /Dests << /first [3 0 R /Fit] >>
                /Outlines << /First << /Title (Top) /Dest /first
                    /First << /Title (Nested) /A << /S /GoTo /D <410042> >> >>
                    /Next << /Title (Ignored) /A << /S /Launch /F (untrusted) >> >> >> >>
                """)
        let reader = try PDFReadingDocument(data:data)
        let entries = try await reader.outline()
        XCTAssertEqual(entries.map(\.level),[0,1,0])
        XCTAssertEqual(entries.map(\.link),[.page(1),.page(2),nil])
        let links = try await reader.annotations(1)
        XCTAssertEqual(links.first?.link,.page(2))
        let editor = try PDFEditingDocument(data:data)
        try await editor.organize(.moveLater,page:1,expected:editor.revision)
        let moved = try PDFReadingDocument(data:await editor.data)
        let revised = try await moved.outline()
        XCTAssertEqual(revised.map(\.link),[.page(2),.page(1),nil])
    }

    @MainActor func testStandardTypeOneFonts() async throws {
        let data = fixture("BT /F 12 Tf 12 35 Td (A'B) Tj /G 12 Tf (A'B) Tj ET", baseFont:"Helvetica")
        let reader = try PDFReadingDocument(data:data)
        let page = try await reader.text(1)
        XCTAssertEqual(page.text,"A’BA'B")
        let points = page.clusters.map { $0.quads[0].topLeft.x }
        XCTAssertEqual(points[4] - points[3],7.2,accuracy:0.001)
        XCTAssertEqual(points[1] - points[0],8.004,accuracy:0.03)
        for base in ["Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique",
                     "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic",
                     "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique"] {
            let sample = fixture("BT /F 10 Tf 12 35 Td (AB) Tj ET",baseFont:base)
            let doc = try PDFReadingDocument(data:sample)
            let text = try await doc.text(1).text
            XCTAssertEqual(text,"AB",base)
        }
        _ = try await PDFMetalDocument(data:data).render(page:1,pixels:CGSize(width:160,height:120))
    }

    @MainActor func testStandardSymbolFontsAndEditing() async throws {
        func sample(_ base: String, _ codes: String, extra: String = "") -> Data {
            fixture("BT /T 12 Tf 12 35 Td <\(codes)> Tj ET",
                annotation: "/Resources << /Font << /T << /Type /Font /Subtype /Type1 /BaseFont /\(base) \(extra) >> >> >>")
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for (base, codes, text, replacement, advance) in [
            ("Symbol", "416162A5E5", "Ααβ∞∑", "∑∞βαΑ", 722.0),
            ("ZapfDingbats", "33342548AC", "✓✔☎★①", "①★☎✔✓", 755.0)
        ] {
            let defined = base == "Symbol" ? StandardSymbols.symbol : StandardSymbols.dingbats
            XCTAssertEqual(defined.count, base == "Symbol" ? 189 : 202)
            let all = defined.keys.sorted().map { String(format: "%02X", $0) }.joined()
            XCTAssertEqual(try program(sample(base, all)).glyphs.count, defined.count)
            let data = sample(base, codes)
            let parsed = try program(data)
            XCTAssertEqual(parsed.glyphs.count, 5)
            XCTAssertEqual(Set(parsed.glyphs.map { $0.id.value }).count, 5)
            XCTAssertEqual(parsed.glyphs[1].transform.tx - parsed.glyphs[0].transform.tx, advance * 0.012, accuracy: 0.02)
            XCTAssertEqual(try PDFReadingSnapshot(data: data).text(1).text, text)
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.replaceBodyText([(try XCTUnwrap(runs.first), replacement)])
            let saved = await editor.data
            let edited = try program(saved)
            XCTAssertEqual(edited.glyphs.map { $0.id.value }, parsed.glyphs.reversed().map { $0.id.value })
            let hits = try await PDFReadingDocument(data: saved).find(replacement)
            XCTAssertEqual(hits.count, 1)
            let output = try await pixels(saved)
            XCTAssertGreaterThan(output.filter { $0 < 128 }.count, 200)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("standard-\(base).pdf"))
            }
        }
        for (base, names, codes, text) in [("Symbol", "/alpha /beta", "6162", "αβ"),
                                           ("ZapfDingbats", "/a19 /a20", "3334", "✓✔")] {
            let custom = sample(base, "4142", extra: "/Encoding << /Differences [65 \(names)] >>")
            XCTAssertEqual(try PDFReadingSnapshot(data: custom).text(1).text, text)
            let actual = try await pixels(custom)
            let reference = try await pixels(sample(base, codes))
            XCTAssertEqual(actual, reference)
        }
        let custom = try program(sample("Symbol", "6162", extra: "/FirstChar 97 /LastChar 98 /Widths [700 800]"))
        XCTAssertEqual(custom.glyphs[1].transform.tx - custom.glyphs[0].transform.tx, 8.4, accuracy: 0.001)
        XCTAssertThrowsError(try program(sample("Symbol", "41", extra: "/Encoding << /Differences [65 /UnknownSymbol] >>")))
        XCTAssertThrowsError(try program(sample("ZapfDingbats", "FF")))
    }

    private func installedFont(_ kind: String, base: String = "ArialMT", name: String = "ArialMT",
                               encoding: String = "/Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /B /A] >>",
                               file: String = "", font: Data = Data(), text: String = "AB") -> Data {
        fixture("BT /T 16 Tf 14 35 Td (\(text)) Tj ET", annotation: """
            /Resources << /Font << /T << /Type /Font /Subtype /\(kind) /BaseFont /\(base) \(encoding)
            /FirstChar 65 /LastChar 67 /Widths [525.5 660 525.5]
            /FontDescriptor << /Type /FontDescriptor /FontName /\(name) /Flags 32 /FontBBox [-665 -325 2000 1040]
            /ItalicAngle 0 /Ascent 905 /Descent -212 /CapHeight 716 /StemV 80 \(file) >> >> >> >>
            """, font: font)
    }

    @MainActor func testInstalledSimpleFontRenderingAndEditing() async throws {
        let arial = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for type in ["TrueType", "Type1"] {
            let data = installedFont(type)
            let reader = try PDFReadingDocument(data: data)
            let matches = try await reader.find("BA")
            XCTAssertEqual(matches.count, 1)
            let editor = try PDFEditingDocument(data: data)
            let runs = try await editor.bodyRuns(page: 1)
            XCTAssertEqual(runs.map(\.text), ["BA"])
            let run = try XCTUnwrap(runs.first)
            do {
                try await editor.correct(run, text: "AB")
                XCTFail("Unequal widths would move following glyphs")
            } catch is PDFUnsupported {}
            try await editor.correct(run, text: "CA")
            let saved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "CA")
            for (source, encoded) in [(data, "AB"), (saved, "CB")] {
                let embedded = installedFont("TrueType", file: "/FontFile2 7 0 R", font: arial, text: encoded)
                let actual = try await pixels(source)
                let expected = try await pixels(embedded)
                XCTAssertEqual(actual, expected, type)
                XCTAssertEqual(try program(source).glyphs.last?.transform.tx ?? 0, 14.408, accuracy: 1e-8)
            }
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("installed-\(type).pdf"))
            }
        }
    }

    func testInstalledSimpleFontRequiresExactMatch() throws {
        for type in ["TrueType", "Type1"] {
            XCTAssertThrowsError(try program(installedFont(type, base: "NoSuchFace", name: "NoSuchFace")))
            XCTAssertThrowsError(try program(installedFont(type, base: "Arial", name: "Arial")))
            XCTAssertThrowsError(try program(installedFont(type, name: "Arial-BoldMT")))
            XCTAssertThrowsError(try program(installedFont(type, encoding: "")))
            XCTAssertThrowsError(try program(installedFont(type, file: "/FontFile2 7 0 R")))
        }
    }

    @MainActor func testSimpleFontMissingWidth() async throws {
        let arial = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for embedded in [false, true] {
            func sample(_ missing: String, full: Bool = false, text: String = "ABC") -> Data {
                let font = embedded ? "/Subtype /TrueType /BaseFont /ArialMT" : "/Subtype /Type1 /BaseFont /Helvetica"
                let range = full ? "/FirstChar 65 /LastChar 67 /Widths [525.5 610 525.5]" : "/FirstChar 66 /LastChar 66 /Widths [610]"
                return fixture("BT /T 10 Tf 14 35 Td (\(text)) Tj ET", annotation: """
                    /Resources << /Font << /T << /Type /Font \(font) /Encoding /WinAnsiEncoding \(range)
                    /FontDescriptor << \(embedded ? "/FontFile2 7 0 R" : "") \(missing) >> >> >> >>
                    """, font: embedded ? arial : Data())
            }
            let source = sample("/MissingWidth 525.5")
            let parsed = try program(source)
            XCTAssertEqual(parsed.glyphs.map(\.transform), try program(sample("", full: true)).glyphs.map(\.transform))
            XCTAssertEqual(parsed.glyphs.last?.transform.tx ?? 0, 17.355, accuracy: 1e-8)
            XCTAssertEqual(try program(sample("")).glyphs.last?.transform.tx ?? 0, 12.1, accuracy: 1e-8)
            XCTAssertThrowsError(try program(sample("/MissingWidth /bad")))
            XCTAssertEqual(try PDFReadingSnapshot(data: source).text(1).text, "ABC")
            let editor = try PDFEditingDocument(data: source)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "CBA")
            let saved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "CBA")
            XCTAssertEqual(try program(saved).glyphs.map(\.transform), parsed.glyphs.map(\.transform))
            let actual = try await pixels(saved)
            let reference = try await pixels(sample("", full: true, text: "CBA"))
            XCTAssertEqual(actual, reference)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let filename = embedded ? "missing-width-ttf.pdf" : "missing-width-base.pdf"
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent(filename))
            }
        }
    }

    @MainActor func testEmbeddedTrueTypeSymbolEncoding() async throws {
        let arial = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func read(_ offset: Int, _ length: Int) -> Int {
            arial[offset..<(offset + length)].reduce(0) { $0 * 256 + Int($1) }
        }
        let tables = stride(from: 12, to: 12 + 16 * read(4, 2), by: 16)
        let record = try XCTUnwrap(tables.first { read($0, 4) == 0x636d6170 })
        let start = read(record + 8, 4)
        func sample(_ prefix: Int, unicode: Bool, encoding: String = "", partial: Bool = false,
                    flags: Int = 4, custom: [UInt8]? = nil) -> Data {
            // The symbol cmap maps byte codes A/B to the outlines of B/C.
            // The PDF text layer deliberately uses unrelated characters X/Y.
            let words = [0, 1, 3, 0, 0, 12,
                         4, 32, 0, 4, 4, 1, 0, prefix + 66, 65535, 0,
                         prefix + 65, 65535, (37 - prefix - 65) & 65535, 1, 0, 0]
            let cmap = custom ?? words.flatMap { [UInt8($0 >> 8), UInt8(truncatingIfNeeded: $0)] }
            var font = arial
            font.replaceSubrange(start..<(start + cmap.count), with: cmap)
            let text = "2 beginbfchar <41> <0058> <42> <0059> endbfchar"
            return fixture("BT /T 12 Tf 16 36 Td (AB) Tj ET", annotation: "/Resources << /Font << /T 10 0 R >> >>",
                font: font, extraObjects: [
                    """
                    << /Type /Font /Subtype /TrueType /BaseFont /ArialMT /FirstChar 65
                    \(partial ? "/LastChar 65 /Widths [600]" : "/LastChar 66 /Widths [600 600]")
                    \(encoding) \(unicode ? "/ToUnicode 11 0 R" : "")
                    /FontDescriptor << /Type /FontDescriptor /FontName /ArialMT /Flags \(flags) /MissingWidth 600 /FontBBox [-665 -325 2000 1040]
                    /ItalicAngle 0 /Ascent 905 /Descent -212 /CapHeight 716 /StemV 80 /FontFile2 7 0 R >> >>
                    """,
                    "<< /Length \(text.utf8.count) >>\nstream\n\(text)\nendstream"
                ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let expected = try await pixels(fixture("BT /F 12 Tf 16 36 Td (BC) Tj ET",
            annotation: "/Resources << /Font << /F << /Subtype /TrueType /BaseFont /ArialMT /Encoding /WinAnsiEncoding /FirstChar 66 /LastChar 67 /Widths [600 600] /FontDescriptor << /FontFile2 7 0 R >> >> >> >>", font: arial))
        for prefix in [0, 0xf000, 0xf100, 0xf200] {
            let partial = try await pixels(sample(prefix, unicode: true, partial: true))
            XCTAssertEqual(partial, expected)
            let source = sample(prefix, unicode: true)
            let parsed = try program(source)
            XCTAssertEqual(parsed.glyphs.map { $0.id.value }, [37, 38])
            let actual = try await pixels(source)
            XCTAssertEqual(actual, expected)
            XCTAssertEqual(try PDFReadingSnapshot(data: source).text(1).text, "XY")
            let editor = try PDFEditingDocument(data: source)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "YX")
            let saved = await editor.data
            let changed = try program(saved)
            XCTAssertEqual(changed.glyphs.map { $0.id.value }, [38, 37])
            XCTAssertEqual(changed.glyphs.map(\.transform), parsed.glyphs.map(\.transform))
            let hits = try await PDFReadingDocument(data: saved).find("YX")
            XCTAssertEqual(hits.count, 1)
            if prefix == 0xf000, let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("symbol-ttf.pdf"))
            }
        }
        func words(_ values: [Int]) -> [UInt8] {
            values.flatMap { [UInt8($0 >> 8), UInt8(truncatingIfNeeded: $0)] }
        }
        // These Unicode and Macintosh subtables deliberately disagree. The
        // Unicode subtable maps A/B to A/B while the PDF byte map gives B/C.
        let unicode = words([4, 32, 0, 4, 4, 1, 0, 66, 65535, 0, 65, 65535, 65507, 1, 0, 0])
        func dual(_ mac: [UInt8]) -> [UInt8] {
            words([0, 2, 1, 0, 0, 20, 3, 1, 0, 20 + mac.count]) + mac + unicode
        }
        var bytes = [UInt8](repeating: 0, count: 256)
        bytes[65] = 37
        bytes[66] = 38
        let mac0 = words([0, 262, 0]) + bytes
        let mac6 = words([6, 14, 0, 65, 2, 37, 38])
        let mac4 = words([4, 36, 0, 4, 4, 1, 0, 66, 65535, 0, 65, 65535, 1, 1, 4, 0, 36, 37])
        let mac12 = words([12, 0, 0, 28, 0, 0, 0, 1, 0, 65, 0, 66, 0, 37])
        let mac13 = words([13, 0, 0, 40, 0, 0, 0, 2, 0, 65, 0, 65, 0, 37, 0, 66, 0, 66, 0, 38])
        let mac2 = words([2, 530, 0] + [Int](repeating: 0, count: 256) + [65, 2, 65535, 2, 38, 39])
        func mixedWords(_ prefix: Int) -> [UInt8] {
            var bitmap = [UInt8](repeating: 0, count: 8192)
            bitmap[0xd800 / 8] = 0x80
            let groups = words([0, 2, 0, prefix + 65, 0, prefix + 66, 0, 37,
                                0xd800, 0xdc00, 0xd800, 0xdc01, 0, 40])
            return words([8, 0, 0, 8232, 0, 0]) + bitmap + groups
        }
        let mac8 = mixedWords(0)
        let mac10 = words([10, 0, 0, 24, 0, 0, 0, 65, 0, 2, 37, 38])
        for map in [mac0, mac2, mac4, mac6, mac8, mac10, mac12, mac13] {
            let source = sample(0, unicode: false, flags: 32, custom: dual(map))
            XCTAssertEqual(try program(source).glyphs.map { $0.id.value }, [37, 38])
            XCTAssertEqual(try PDFReadingSnapshot(data: source).text(1).text, "BC")
            let actual = try await pixels(source)
            XCTAssertEqual(actual, expected)
        }
        // A symbolic face may also advertise WinAnsi or Differences.
        // The same embedded font without the symbol flag uses those names.
        let ansi = "/Encoding /WinAnsiEncoding"
        let differences = "/Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 /B /A] >>"
        for (encoding, ordinary) in [(ansi, [UInt32(36), 37]), (differences, [UInt32(37), 36])] {
            let symbolic = sample(0, unicode: false, encoding: encoding, custom: dual(mac2))
            XCTAssertEqual(try program(symbolic).glyphs.map { $0.id.value }, [37, 38])
            XCTAssertEqual(try PDFReadingSnapshot(data: symbolic).text(1).text, "BC")
            let regular = sample(0, unicode: false, encoding: encoding, flags: 32, custom: dual(mac2))
            XCTAssertEqual(try program(regular).glyphs.map { $0.id.value }, ordinary)
        }
        var keys = [Int](repeating: 0, count: 256)
        keys[0xf1] = 8
        let headers = [0, 0, 0, 0, 65, 2, 1, 2, 36, 37]
        let symbol2 = words([2, 538, 0] + keys + headers)
        let symbol10 = words([10, 0, 0, 24, 0, 0, 0, 0xf141, 0, 2, 37, 38])
        func windows(_ map: [UInt8]) -> [UInt8] {
            words([0, 2, 3, 0, 0, 20, 3, 1, 0, 20 + map.count]) + map + unicode
        }
        let symbol8 = mixedWords(0xf100)
        for (format, map) in [(2, symbol2), (8, symbol8), (10, symbol10)] {
            let input = sample(0, unicode: true, encoding: ansi, custom: windows(map))
            let rendered = try await pixels(input)
            XCTAssertEqual(rendered, expected)
            let editor = try PDFEditingDocument(data: input)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "YX")
            let edited = await editor.data
            XCTAssertEqual(try program(edited).glyphs.map { $0.id.value }, [38, 37])
            let hits = try await PDFReadingDocument(data: edited).find("YX")
            XCTAssertEqual(hits.count, 1)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let file = "symbol-format\(format).pdf"
                try edited.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
            }
        }
        var lead = symbol8
        lead[12 + 0xf141 / 8] |= 0x40
        var leadFont = arial
        let leadMap = windows(lead)
        leadFont.replaceSubrange(start..<(start + leadMap.count), with: leadMap)
        let mapped = try XCTUnwrap(TrueTypeEncoding(leadFont))
        XCTAssertNil(try mapped.glyph(0xf141))
        XCTAssertEqual(try mapped.glyph(0xf142), 38)
        var overlap = symbol8, excess = symbol8, overflow = symbol8
        overlap.replaceSubrange(8220..<8224, with: words([0, 0xf142]))
        excess[8207] = 3
        overflow.replaceSubrange(8216..<8220, with: words([0, 65535]))
        for bad in [overlap, excess, overflow, words([8, 0, 0, 12, 0, 0])] {
            XCTAssertThrowsError(try program(sample(0, unicode: false, encoding: ansi, custom: windows(bad))))
        }
        var badKey = symbol2, badRange = symbol2
        badKey[7] = 1
        badRange[533] = 12
        for bad in [badKey, badRange, words([10, 0, 0, 20, 0, 0, 0, 65, 65535, 65535])] {
            XCTAssertThrowsError(try program(sample(0, unicode: false, encoding: ansi, custom: windows(bad))))
        }
        let both = words([0, 2, 1, 0, 0, 20, 3, 0, 0, 34]) + mac6 + unicode
        XCTAssertEqual(try program(sample(0, unicode: false, custom: both)).glyphs.map { $0.id.value }, [36, 37])
        let mac = sample(0, unicode: true, flags: 32, custom: dual(mac0))
        let macEditor = try PDFEditingDocument(data: mac)
        let macRuns = try await macEditor.bodyRuns(page: 1)
        try await macEditor.correct(XCTUnwrap(macRuns.first), text: "YX")
        let savedMac = await macEditor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: savedMac).text(1).text, "YX")
        XCTAssertEqual(try program(savedMac).glyphs.map { $0.id.value }, [38, 37])
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try savedMac.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mac-byte-map.pdf"))
        }
        for bad in [words([0, 6, 0]), words([6, 10, 0, 65, 65535]), words([12, 0, 0, 16, 0, 0, 0, 1]),
                    words([4, 32, 0, 4, 4, 1, 0, 66, 65535, 0, 65, 65535, 1, 1, 65534, 0])] {
            XCTAssertThrowsError(try program(sample(0, unicode: false, flags: 32, custom: dual(bad))))
        }
        XCTAssertEqual(try PDFReadingSnapshot(data: sample(0xf000, unicode: false)).text(1).text, "BC")
        XCTAssertThrowsError(try program(sample(0xf000, unicode: true, encoding: "/Encoding /Unknown")))
    }

    @MainActor func testAdobeGlyphNames() async throws {
        XCTAssertEqual(SimpleGlyphNames.adobe.count, 4281)
        for (name, text) in [("afii10017", "А"), ("alefarabic", "ا"), ("dalethatafpatah", "\u{05D3}\u{05B2}"),
                             ("uni00660069.alt", "fi"), ("f_f_i", "ffi"), ("u1F600", "😀"),
                             ("A_u020007_uni0301.ss01", "A𠀇\u{0301}"), ("uni4e2d", "中"),
                             ("Unknown_A", "A"), ("oneoldstyle", "1")] {
            XCTAssertEqual(SimpleGlyphNames.text(name), text, name)
        }
        for bad in [".notdef", "u110000", "uD800", "uniD83DDE00", "uni0041D800", "u+041", "uni+041",
                    "uni123", "u1f600", "uni000000", "UnknownGlyph"] {
            XCTAssertNil(SimpleGlyphNames.text(bad), bad)
        }
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        func sample(_ names: String, _ text: String, unicode: Bool = false) -> Data {
            let body = "1 beginbfchar <41> <0058> endbfchar"
            return fixture("BT /T 16 Tf 16 32 Td (\(text)) Tj ET",
                annotation: "/Resources << /Font << /T 10 0 R >> >>", font: font, extraObjects: ["""
                << /Type /Font /Subtype /TrueType /BaseFont /ArialMT /FirstChar 65 /LastChar 67
                /Widths [600 600 600] /FontDescriptor << /FontFile2 7 0 R >>
                /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [65 \(names)] >>
                \(unicode ? "/ToUnicode 11 0 R" : "") >>
                """, "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"])
        }
        let names = "/alpha /beta /gamma"
        let source = sample(names, "ABC")
        let overridden = sample(names, "ABC", unicode: true)
        XCTAssertEqual(try PDFReadingSnapshot(data: source).text(1).text, "αβγ")
        XCTAssertEqual(try PDFReadingSnapshot(data: overridden).text(1).text, "Xβγ")
        let editor = try PDFEditingDocument(data: source)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "γβα")
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "γβα")
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for (data, codes) in [(source, "ABC"), (overridden, "ABC"), (saved, "CBA")] {
            let actual = try await pixels(data)
            let expected = try await pixels(sample("/uni03B1 /u03B2 /gamma.alt", codes))
            XCTAssertEqual(actual, expected)
        }
        let proc = "6 0 0 0 5 7 d1 0 0 5 7 re f"
        let ligatures = fixture("BT /T 14 Tf 14 35 Td (ABC) Tj ET",
            annotation: "/Resources << /Font << /T 10 0 R >> >>", extraObjects: ["""
            << /Type /Font /Subtype /Type3 /FontBBox [0 0 6 7] /FontMatrix [.1 0 0 .1 0 0]
            /Encoding << /Differences [65 /f_f_i.alt /uni00660069 /u1F600] >>
            /CharProcs << /f_f_i.alt 11 0 R /uni00660069 11 0 R /u1F600 11 0 R >>
            /FirstChar 65 /LastChar 67 /Widths [6 6 6] /Resources << >> >>
            """, "<< /Length \(proc.utf8.count) >>\nstream\n\(proc)\nendstream"])
        XCTAssertEqual(try program(ligatures).glyphs.count, 3)
        let reader = try PDFReadingDocument(data: ligatures)
        let page = try await reader.text(1)
        XCTAssertEqual(page.text, "ffifi😀")
        XCTAssertEqual(page.clusters.count, 3)
        let hits = try await reader.find("ifi😀")
        let hit = try XCTUnwrap(hits.first)
        let selection = try await reader.selection(from: hit.start, to: hit.end)
        XCTAssertEqual(selection.first?.text, "ffifi😀")
        XCTAssertEqual(selection.first?.quads.count, 3)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("agl-edited.pdf"))
            try ligatures.write(to: URL(fileURLWithPath: dir).appendingPathComponent("agl-ligatures.pdf"))
        }
    }

    @MainActor func testSimpleEncodingDictionaries() async throws {
        let arial = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        for embedded in [false, true] {
            func sample(_ encoding: String, _ text: String = "ABC") -> Data {
                let font = embedded
                    ? "/Subtype /TrueType /BaseFont /ArialMT /FirstChar 65 /LastChar 67 /Widths [600 600 600] /FontDescriptor << /FontFile2 7 0 R >>"
                    : "/Subtype /Type1 /BaseFont /Helvetica"
                return fixture("BT /T 14 Tf 14 35 Td (\(text)) Tj ET",
                    annotation: "/Resources << /Font << /T << /Type /Font \(font) /Encoding \(encoding) >> >> >>",
                    font: embedded ? arial : Data())
            }
            let source = sample("<< /BaseEncoding /WinAnsiEncoding /Differences [65 /B /uni0041] >>")
            let reference = sample("/WinAnsiEncoding", "BAC")
            XCTAssertEqual(try PDFReadingSnapshot(data: source).text(1).text, "BAC")
            XCTAssertEqual(try program(source).glyphs.map { $0.id.value }, try program(reference).glyphs.map { $0.id.value })
            let editor = try PDFEditingDocument(data: source)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "ABC")
            let saved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "ABC")
            let plain = sample("/WinAnsiEncoding")
            XCTAssertEqual(try program(saved).glyphs.map { $0.id.value }, try program(plain).glyphs.map { $0.id.value })
            func pixels(_ data: Data) async throws -> Data {
                let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
                return try XCTUnwrap(image.dataProvider?.data) as Data
            }
            let actual = try await pixels(saved)
            let expected = try await pixels(plain)
            XCTAssertEqual(actual, expected)
            let custom = sample("<< /Differences [65 /B /A /C] >>")
            XCTAssertEqual(try PDFReadingSnapshot(data: custom).text(1).text, "BAC")
            XCTAssertThrowsError(try program(sample("<< /Differences [255 /B /A] >>")))
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let name = embedded ? "differences-ttf.pdf" : "differences-base.pdf"
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }

    @MainActor func testMoveMixedObjectsAcrossRotations() async throws {
        for angle in [0, 90, 180, 270] {
            let stream = """
                BT /G 8 Tf 85 Tz 1.5 Ts 12 TL 1 0.1 0 1 16 51 Tm [(A) 70 (B)] TJ (C) Tj T* (D) Tj ET
                q 10 0 0 8 28 21 cm /Im Do Q
                q 1 0 0 1 40 14 cm /Fm Do Q
                q 1 0 0 1 55 14 cm /Fm Do Q
                """
            let source = fixture(stream, rotation: angle, form: "BT /G 6 Tf 1 2 Td (F) Tj ET",
                                 second: stream, baseFont: "Helvetica")
            let editor = try PDFEditingDocument(data: source)
            let original = try await editor.pageObjects(page: 1)
            let second = try await editor.pageObjects(page: 2)
            XCTAssertEqual(original.map(\.kind), [.text("AB"), .text("C"), .text("D"), .image, .form, .form])
            guard original.count == 6, let other = second.first else { return XCTFail("missing object") }
            let delta = CGSize(width: 3, height: -2)
            for invalid in [[original[0], original[0]], [original[1], other], []] {
                do { try await editor.moveObjects(invalid, by: delta); XCTFail("invalid selection") } catch {}
            }
            do {
                try await editor.moveObjects(original, by: CGSize(width: 300, height: 0))
                XCTFail("off page")
            } catch {}
            let unchanged = await editor.data
            XCTAssertEqual(unchanged, source)
            let targets = [original[4], original[0], original[3]]
            try await editor.moveObjects(targets, by: delta)
            do { try await editor.moveObjects(targets, by: delta); XCTFail("stale selection") } catch {}
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
            defer { try? FileManager.default.removeItem(at: url) }
            try await editor.save(to: url, expected: editor.revision)
            let reopened = try await ViewerRevision.open(url)
            let copy = try XCTUnwrap(reopened.editor)
            let after = try await copy.pageObjects(page: 1)
            let untouched = try await copy.pageObjects(page: 2)
            XCTAssertEqual(second.map(\.bounds), untouched.map(\.bounds))
            XCTAssertEqual(original.map(\.kind), after.map(\.kind))
            for (a, b) in zip(original, after) {
                let selected = targets.contains { $0.id == a.id }
                XCTAssertEqual(b.bounds.minX - a.bounds.minX, selected ? delta.width : 0, accuracy: 0.001)
                XCTAssertEqual(b.bounds.minY - a.bounds.minY, selected ? delta.height : 0, accuracy: 0.001)
            }
            for backend in [PDFReferenceBackend.mvg, .quartz] {
                _ = try await reopened.image(1, width: 320, backend: backend)
            }
            await editor.undo()
            let restored = await editor.data
            XCTAssertEqual(restored, source)
            await editor.redo()
            let redone = await editor.data
            XCTAssertEqual(redone, try Data(contentsOf: url))
        }
    }

    @MainActor func testMoveTextPixelsPreserveFollowingLine() async throws {
        let source = fixture("BT /G 9 Tf 12 49 Td 28 TL (AB) Tj T* (CD) Tj ET", baseFont: "Helvetica")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        try source.write(to: file)
        let original = try await ViewerRevision.open(file)
        let editor = try XCTUnwrap(original.editor)
        let items = try await editor.pageObjects(page: 1)
        try await editor.moveObjects([XCTUnwrap(items.first)], by: CGSize(width: 12, height: 4))
        let output = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: output) }
        try await editor.save(to: output, expected: editor.revision)
        let changed = try await ViewerRevision.open(output)
        func ink(_ image: CGImage) throws -> [CGRect] {
            let data = try XCTUnwrap(image.dataProvider?.data)
            let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
            var boxes = [CGRect.null, CGRect.null]
            for y in 0..<image.height {
                for x in 0..<image.width where bytes[y * image.bytesPerRow + 4 * x + 1] < 180 {
                    let i = y < image.height / 2 ? 0 : 1
                    boxes[i] = boxes[i].union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            return boxes
        }
        for backend in [PDFReferenceBackend.mvg, .quartz] {
            let a = try await ink(original.image(1, width: 320, backend: backend))
            let b = try await ink(changed.image(1, width: 320, backend: backend))
            XCTAssertTrue(a.allSatisfy { !$0.isEmpty })
            XCTAssertEqual(a[0].offsetBy(dx: 48, dy: 16), b[0])
            XCTAssertEqual(a[1], b[1])
        }
    }

    @MainActor func testPageImageEditsPreserveSharedResources() async throws {
        let draw = "q 10 0 0 20 14 18 cm /Im Do Q"
        let source = fixture(draw + " q 20 0 0 12 48 26 cm /Im Do Q BT /G 12 Tf 20 52 Td (ABC) Tj ET",
                             rotation: 90, second: draw, baseFont: "Helvetica")
        let editor = try PDFEditingDocument(data: source)
        let original = try await editor.pageImages(page: 1)
        let second = try await editor.pageImages(page: 2)
        XCTAssertEqual(original.count, 2)
        XCTAssertEqual(original[0].bounds, CGRect(x: 8, y: 6, width: 20, height: 10))
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try PDFStampImage(XCTUnwrap(context.makeImage()))
        try await editor.updatePageImage(original[0], replacement: image, offset: CGSize(width: 2, height: 3),
                                         scale: 0.5, clockwiseTurns: 1)
        do { try await editor.deletePageImage(original[1]); XCTFail("stale image") } catch {}
        let moved = try await editor.pageImages(page: 1)
        XCTAssertEqual(moved[0].bounds, CGRect(x: 17.5, y: 9, width: 5, height: 10))
        XCTAssertEqual(moved[1].bounds, original[1].bounds)
        let frame = CGRect(x: 35, y: 60, width: 10, height: 12)
        try await editor.insertPageImage(image, page: 1, in: frame, expected: editor.revision)
        let inserted = try await editor.pageImages(page: 1)
        XCTAssertEqual(inserted.last?.bounds, frame)
        try await editor.deletePageImage(inserted[1])
        await editor.undo()
        let undone = try await editor.pageImages(page: 1)
        XCTAssertEqual(undone.map(\.bounds), inserted.map(\.bounds))
        await editor.redo()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        try await editor.save(to: file, expected: editor.revision)
        let saved = try Data(contentsOf: file)
        let reopened = try PDFEditingDocument(data: saved)
        let first = try await reopened.pageImages(page: 1)
        let other = try await reopened.pageImages(page: 2)
        XCTAssertEqual(first.map(\.bounds), [moved[0].bounds, frame])
        XCTAssertEqual(other.map(\.bounds), second.map(\.bounds))
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "ABC")
        _ = try await PDFMetalDocument(data: saved).render(page: 1, pixels: CGSize(width: 120, height: 160))
    }

    @MainActor func testQuotedTextEdits() async throws {
        let stream = """
            BT /G 7 Tf 14 TL 14 60 Td (Top) Tj (AB)' (Tail) Tj
            1.23456789 % preserve spacing
            .23456789 (C D)" (E F) Tj (Last)' ET
            """
        let expected = fixture("""
            BT /G 7 Tf 14 TL 14 60 Td (Top) Tj T* (BA) Tj (Tail) Tj
            1.23456789 Tw .23456789 Tc T* (D C) Tj (E F) Tj T* (Last) Tj ET
            """, baseFont: "Helvetica")
        let original = fixture(stream, baseFont: "Helvetica")
        let editor = try PDFEditingDocument(data: original)
        let runs = try await editor.bodyRuns(page: 1)
        XCTAssertEqual(runs.map(\.text), ["Top", "AB", "Tail", "C D", "E F", "Last"])
        guard runs.count == 6 else { return }
        try await editor.correct(runs[3], text: "D C")
        let revised = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(revised[1], "BA")])
        let saved = await editor.data
        let actual = try program(saved)
        let control = try program(expected)
        XCTAssertEqual(actual.glyphs.map(\.id), control.glyphs.map(\.id))
        XCTAssertEqual(actual.glyphs.map(\.transform), control.glyphs.map(\.transform))
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let rendered = try await pixels(saved)
        let reference = try await pixels(expected)
        XCTAssertEqual(rendered, reference)
        let reopened = try PDFEditingDocument(data: saved)
        let restored = try await reopened.bodyRuns(page: 1)
        XCTAssertEqual(restored.map(\.bounds), runs.map(\.bounds))
        let batch = try PDFEditingDocument(data: original)
        let items = try await batch.bodyRuns(page: 1)
        try await batch.replaceBodyText([(items[3], ""), (items[1], "XYZ")])
        let shorter = try await batch.bodyRuns(page: 1)
        XCTAssertEqual(shorter.map(\.text), ["Top", "XYZ", "Tail", "E F", "Last"])
        for (i, j) in [(0, 0), (2, 2), (3, 4), (4, 5)] {
            XCTAssertEqual(shorter[i].bounds.minX, runs[j].bounds.minX, accuracy: 0.0001)
            XCTAssertEqual(shorter[i].bounds.minY, runs[j].bounds.minY, accuracy: 0.0001)
        }
        for angle in [0, 90, 180, 270] {
            let move = try PDFEditingDocument(data: fixture(stream, rotation: angle, baseFont: "Helvetica"))
            let objects = try await move.pageObjects(page: 1)
            XCTAssertEqual(objects.map(\.kind), runs.map { .text($0.text) })
            guard objects.count == 6 else { return }
            try await move.moveObjects([objects[1], objects[3]], by: CGSize(width: 2, height: 3))
            let moved = try await move.pageObjects(page: 1)
            for i in objects.indices {
                let box = [1, 3].contains(i) ? objects[i].bounds.offsetBy(dx: 2, dy: 3) : objects[i].bounds
                XCTAssertEqual(moved[i].bounds.minX, box.minX, accuracy: 0.0001)
                XCTAssertEqual(moved[i].bounds.minY, box.minY, accuracy: 0.0001)
            }
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("quoted-edits.pdf"))
            try expected.write(to: URL(fileURLWithPath: dir).appendingPathComponent("quoted-control.pdf"))
        }
    }

    @MainActor func testBatchBodyEditKeepsKerning() async throws {
        let data = fixture("BT /G 10 Tf 14 42 Td [(A) 220 (BC)] TJ (END) Tj ET", baseFont: "Helvetica")
        let editor = try PDFEditingDocument(data: data)
        let before = try PDFReadingSnapshot(data: data).text(1)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(XCTUnwrap(runs.first), "XYZ")])
        let updated = await editor.data
        let after = try PDFReadingSnapshot(data: updated).text(1)
        XCTAssertEqual(after.clusters.map(\.quads), before.clusters.map(\.quads))
        XCTAssertEqual(after.text, "XYZEND")
    }

    @MainActor func testBodyReplacementDeletionAndAdvance() async throws {
        let stream = """
            BT /G 7 Tf 85 Tz 0.1 Tc 1.2 Tw 13 TL 13 53 Td
            [40 (A B) -30 (CD)] TJ (Tail) Tj T* (Erase) Tj (Keep) Tj T* (Next) Tj ET
            """
        let original = fixture(stream, rotation: 90, second: stream, baseFont: "Helvetica")
        let editor = try PDFEditingDocument(data: original)
        let runs = try await editor.bodyRuns(page: 1)
        XCTAssertEqual(runs.map(\.text), ["A BCD", "Tail", "Erase", "Keep", "Next"])
        guard runs.count == 5 else { return XCTFail("runs") }
        for invalid in ["🤖", "A\nB", String(repeating: "X", count: 50)] {
            do {
                try await editor.replaceBodyText([(runs[0], "OK"), (runs[1], invalid)])
                XCTFail("accepted invalid batch")
            } catch {}
        }
        let unchanged = await editor.data
        XCTAssertEqual(unchanged, original)
        try await editor.replaceBodyText([(runs[2], ""), (runs[0], "Revised")])
        do { try await editor.replaceBodyText([(runs[3], "")]); XCTFail("stale run") } catch {}
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try await editor.save(to: url, expected: editor.revision)
        let reopened = try await ViewerRevision.open(url)
        let copy = try XCTUnwrap(reopened.editor)
        let new = try await copy.bodyRuns(page: 1)
        XCTAssertEqual(new.map(\.text), ["Revised", "Tail", "Keep", "Next"])
        for (old, now) in zip([runs[1], runs[3], runs[4]], new.dropFirst()) {
            XCTAssertEqual(old.bounds.minX, now.bounds.minX, accuracy: 0.0001)
            XCTAssertEqual(old.bounds.minY, now.bounds.minY, accuracy: 0.0001)
        }
        let hits = try await reopened.reader.find("Revised")
        let removed = try await reopened.reader.find("Erase")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(removed.map(\.start.page), [2])
        for backend in [PDFReferenceBackend.mvg, .quartz] {
            _ = try await reopened.image(1, width: 320, backend: backend)
        }
        let first = try XCTUnwrap(new.first)
        try await copy.replaceBodyText([(first, "Hi")])
        let shorter = try await copy.bodyRuns(page: 1)
        XCTAssertEqual(shorter.first?.text, "Hi")
        await editor.undo()
        let restored = await editor.data
        XCTAssertEqual(restored, original)
        await editor.redo()
        let redone = await editor.data
        XCTAssertEqual(redone, try Data(contentsOf: url))
    }

    @MainActor func testBodyEditsOnSampleBooks() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let source = env["PDF_PRINT_SAMPLES"], let output = env["PDF_PRINT_OUTPUT"] else { return }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: source),
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "pdf" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let original = try Data(contentsOf: file)
            let editor = try PDFEditingDocument(data: original)
            let count = try PDFReadingSnapshot(data: original).count
            var verified = false
            for page in 1...count {
                let runs = try await editor.bodyRuns(page: page)
                guard let line = runs.first(where: { $0.text.count >= 4 && !$0.text.contains(where: \.isWhitespace) }),
                      let other = runs.first(where: { $0.id != line.id }) else { continue }
                let replacement = String(line.text.dropLast())
                try await editor.replaceBodyText([(line, replacement), (other, "")])
                let url = URL(fileURLWithPath: output).appendingPathComponent("text-" + file.lastPathComponent)
                try await editor.save(to: url, expected: editor.revision)
                let revision = try await ViewerRevision.open(url)
                let copy = try XCTUnwrap(revision.editor)
                let actual = try await copy.bodyRuns(page: page)
                XCTAssertEqual(actual.map(\.text), runs.filter { $0.id != other.id }.map {
                    $0.id == line.id ? replacement : $0.text
                })
                let text = try await revision.reader.text(page)
                XCTAssertTrue(text.text.contains(replacement))
                for backend in [PDFReferenceBackend.quartz, .mvg] {
                    _ = try await revision.image(page, width: 640, backend: backend)
                }
                XCTAssertEqual(try Data(contentsOf: file), original)
                print("Verified body edit and deletion", file.lastPathComponent, page)
                verified = true
                break
            }
            XCTAssertTrue(verified, file.lastPathComponent)
        }
    }

    @MainActor func testCorrectTextKeepsGeometryAndSharedPage() async throws {
        let original = fixture("BT /G 12 Tf 12 35 Td [(AB) 30 (C)] TJ (D) Tj /Span << /ActualText (X) >> BDC (E) Tj EMC ET",baseFont:"Helvetica")
        let editor = try PDFEditingDocument(data:original)
        try await editor.organize(.duplicate,page:1,expected:editor.revision)
        let runs = try await editor.bodyRuns(page:1)
        XCTAssertEqual(runs.map(\.text),["ABC","D"])
        try await editor.correct(runs[0],text:"XYZ")
        let edited = await editor.data
        let reader = try PDFReadingDocument(data:edited)
        let first = try await reader.text(1)
        let second = try await reader.text(2)
        XCTAssertEqual(first.text,"XYZDX")
        XCTAssertEqual(second.text,"ABCDX")
        XCTAssertEqual(first.clusters.map(\.quads),second.clusters.map(\.quads))
        let matches = try await reader.find("XYZ")
        XCTAssertEqual(matches.count,1)
        _ = try await PDFMetalDocument(data:edited).render(page:1,pixels:CGSize(width:160,height:120))
        do { try await editor.correct(runs[1],text:"P"); XCTFail("stale run") } catch {}
        let fresh = try await editor.bodyRuns(page:1)
        do { try await editor.correct(fresh[0],text:"length"); XCTFail("reflow") } catch {}
        let preserved = await editor.data
        XCTAssertEqual(preserved,edited)
        await editor.undo()
        let restored = try await editor.bodyRuns(page:1)
        XCTAssertEqual(restored.map(\.text),["ABC","D"])
    }

    @MainActor func testPrintedPageNavigation() async throws {
        for (spec, expected) in [
            ("/S /R /St 9", ["IX", "X"]),
            ("/S /a /St 26", ["z", "aa"]),
            ("/S /A /St 28", ["BB", "CC"]),
            ("/P <FEFF7B2C> /S /D /St 8", ["第8", "第9"]),
            ("/P (Plate)", ["Plate", "Plate"]),
            ("/S /r /St 0", []),
        ] {
            let data = fixture("", second: "", catalog: "/PageLabels << /Nums [0 << \(spec) >>] >>")
            let labels = try await PDFReadingDocument(data: data).pageLabels()
            XCTAssertEqual(labels, expected)
        }
        let numbering = ViewerNumbering(count: 4, labels: ["iv", "iv", "1", ""])
        XCTAssertEqual(numbering.matches(" iv "), [1, 2])
        XCTAssertEqual(numbering.matches("1"), [1, 3])
        XCTAssertEqual(numbering.matches("4"), [4])
        XCTAssertEqual(numbering.matches("0"), [])
        XCTAssertEqual(numbering.title(2), "iv · 2")
        XCTAssertEqual(numbering.title(4), "4")
    }

    @MainActor func testLabelsFollowSourcePages() async throws {
        let data = fixture("", second:"", catalog:"/PageLabels << /Nums [0 << /S /r /St 5 /P (test) >>] >>")
        let editor = try PDFEditingDocument(data:data)
        try await editor.organize(.moveLater,page:1,expected:editor.revision)
        try await editor.organize(.duplicate,page:1,expected:editor.revision)
        try await editor.organize(.insertBlank,page:2,expected:editor.revision)
        let saved = await editor.data
        let labelsAfterEditing = try await PDFReadingDocument(data: saved).pageLabels()
        XCTAssertEqual(labelsAfterEditing, ["testvi", "testvi", "3", "testv"])
        let provider = try XCTUnwrap(CGDataProvider(data:saved as CFData))
        let doc = try XCTUnwrap(CGPDFDocument(provider))
        let labels = try XCTUnwrap(dict(try XCTUnwrap(doc.catalog),"PageLabels"))
        let kids = try XCTUnwrap(list(labels,"Kids"))
        var leaf: Dict?
        XCTAssertTrue(CGPDFArrayGetDictionary(kids,0,&leaf))
        let nums = try XCTUnwrap(list(try XCTUnwrap(leaf),"Nums"))
        XCTAssertEqual(CGPDFArrayGetCount(nums),8)
        for (position, value) in [6,6,3,5].enumerated() {
            var item: Dict?
            XCTAssertTrue(CGPDFArrayGetDictionary(nums,position*2+1,&item))
            let fields = try XCTUnwrap(item)
            XCTAssertEqual(try integer(fields,"St"),value)
            XCTAssertEqual(PDFCoreTests.name(fields,"S"),position == 2 ? "D" : "r")
            XCTAssertEqual(string(fields,"P"),position == 2 ? nil : "test")
        }
        withExtendedLifetime(doc) {}
    }

    @MainActor func testShapeGeometryAfterMoveSaveAndPrint() async throws {
        for rotation in [0, 90, 180, 270] {
            let editor = try PDFEditingDocument(data: fixture("", rotation: rotation))
            let start = CGPoint(x: 12, y: 25), end = CGPoint(x: 44, y: 25)
            let triangle = [CGPoint(x: 10, y: 34), CGPoint(x: 25, y: 48), CGPoint(x: 40, y: 34)]
            let actions: [PDFPageEdit] = [
                .ellipse(CGRect(x: 10, y: 5, width: 32, height: 12), width: 2, color: .red),
                .line(from: start, to: end, arrow: true, width: 2, color: .red),
                .polyline(points: triangle, closed: true, width: 2, color: .red),
                .polyline(points: triangle.map { CGPoint(x: $0.x, y: $0.y + 3) }, closed: false, width: 1, color: .red),
                .line(from: CGPoint(x: 50, y: 8), to: CGPoint(x: 50, y: 46), arrow: false, width: 1, color: .red)
            ]
            try await editor.apply(actions.map { .init(page: 1, action: $0) }, expected: editor.revision)
            let before = await editor.data
            let original = try await PDFReadingDocument(data: before).annotations(1)
            XCTAssertEqual(original.map(\.kind), ["Circle", "Line", "Polygon", "PolyLine", "Line"])
            let moves = original.map { PDFEdit(page: 1, action: .move(index: $0.id, by: CGSize(width: 3, height: 4))) }
            try await editor.apply(moves, expected: editor.revision)
            await editor.undo()
            let undone = await editor.data
            XCTAssertEqual(undone, before)
            await editor.redo()
            try await editor.apply([.init(page: 1, action: .comment(index: 2, text: "区域"))], expected: editor.revision)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
            defer { try? FileManager.default.removeItem(at: url) }
            try await editor.save(to: url, expected: editor.revision)
            let data = try Data(contentsOf: url)
            let items = try await PDFReadingDocument(data: data).annotations(1)
            XCTAssertEqual(items.map(\.bounds), original.map { $0.bounds.offsetBy(dx: 3, dy: 4) })
            XCTAssertEqual(items[2].contents, "区域")
            let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: data as CFData)!))
            let page = try XCTUnwrap(doc.page(at: 1))
            let annotations = try XCTUnwrap(list(try XCTUnwrap(page.dictionary), "Annots"))
            let geometry = try PageGeometry(XCTUnwrap(PDFDocumentRef(data: data).page(at: 1)))
            for (i, expected) in [(1, [start, end]), (2, triangle), (3, triangle.map { CGPoint(x: $0.x, y: $0.y + 3) })] {
                var fields: Dict?
                XCTAssertTrue(CGPDFArrayGetDictionary(annotations, i, &fields))
                let dictionary = try XCTUnwrap(fields)
                let values = try numbers(list(dictionary, i == 1 ? "L" : "Vertices"), expected.count * 2)
                for (j, point) in expected.enumerated() {
                    let actual = CGPoint(x: values[2*j], y: values[2*j+1]).applying(geometry.userToPage)
                    XCTAssertEqual(actual, CGPoint(x: point.x + 3, y: point.y + 4))
                }
                if i == 1 {
                    var ending: UnsafePointer<CChar>?
                    XCTAssertTrue(CGPDFArrayGetName(try XCTUnwrap(list(dictionary, "LE")), 1, &ending))
                    XCTAssertEqual(String(cString: try XCTUnwrap(ending)), "OpenArrow")
                }
            }
            let viewer = try await ViewerRevision.load(PDFEditingDocument(data: data))
            let image = try await viewer.image(1, width: geometry.size.width * 2)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            func red(_ x: Int, _ y: Int) -> Bool {
                let i = y * 2 * image.bytesPerRow + x * 8
                return bytes[i+2] > 160 && bytes[i+1] < 100
            }
            XCTAssertTrue(red(29, 9)) // ellipse top
            XCTAssertFalse(red(29, 15))
            XCTAssertTrue(red(30, 29)) // shaft
            XCTAssertTrue(red(38, 33)) // arrow wing
            XCTAssertTrue(red(28, 38)) // closed edge
            XCTAssertFalse(red(28, 41)) // open polyline
            XCTAssertTrue(red(53, 18))
            let printed = try await viewer.image(1, width: geometry.size.width * 2, annotations: .print)
            XCTAssertEqual(try XCTUnwrap(printed.dataProvider?.data) as Data, bytes)
            try await editor.apply(items.map { .init(page: 1, action: .remove(index: $0.id)) }, expected: editor.revision)
            let removed = try await PDFReadingDocument(data: editor.data).annotations(1)
            XCTAssertTrue(removed.isEmpty)
        }
    }

    @MainActor func testInvalidShapeDoesNotPartiallyCommit() async throws {
        let initial = fixture("")
        let editor = try PDFEditingDocument(data: initial)
        let point = CGPoint(x: 10, y: 10)
        let invalid: [PDFPageEdit] = [
            .ellipse(.zero, width: 1, color: .red),
            .line(from: point, to: point, arrow: true, width: 1, color: .red),
            .polyline(points: [point, point, point], closed: true, width: 1, color: .red)
        ]
        for action in invalid {
            do {
                try await editor.apply([.init(page: 1, action: .note(at: point, text: "test", color: .red)),
                                        .init(page: 1, action: action)], expected: editor.revision)
                XCTFail("Invalid shape accepted")
            } catch is PDFUnsupported {}
            let result = await editor.data
            XCTAssertEqual(result, initial)
        }
    }

    @MainActor func testMoveInkOnCroppedRotatedPages() async throws {
        for rotation in [0, 90, 180, 270] {
            let editor = try PDFEditingDocument(data: fixture("", rotation: rotation))
            let ink = PDFPageEdit.ink(paths: [[CGPoint(x: 10, y: 12), CGPoint(x: 32, y: 35)]],
                                       width: 2, color: .red)
            try await editor.apply([.init(page: 1, action: ink)], expected: editor.revision)
            let before = await editor.data
            let items = try await PDFReadingDocument(data: before).annotations(1)
            let item = try XCTUnwrap(items.first)
            func move(_ delta: CGSize) async throws {
                try await editor.apply([.init(page: 1, action: .move(index: item.id, by: delta))],
                                       expected: editor.revision)
            }
            try await move(CGSize(width: 7, height: 9))
            let moved = await editor.data
            let after = try await PDFReadingDocument(data: moved).annotations(1)
            XCTAssertEqual(after.first?.bounds, item.bounds.offsetBy(dx: 7, dy: 9))
            let doc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: moved as CFData)!))
            let page = try XCTUnwrap(doc.page(at: 1))
            let annotations = try XCTUnwrap(list(try XCTUnwrap(page.dictionary), "Annots"))
            var inkFields: Dict?
            XCTAssertTrue(CGPDFArrayGetDictionary(annotations, 0, &inkFields))
            var stroke: List?
            let paths = try XCTUnwrap(list(try XCTUnwrap(inkFields), "InkList"))
            XCTAssertTrue(CGPDFArrayGetArray(paths, 0, &stroke))
            let points = try numbers(stroke, 4)
            let map = try PageGeometry(XCTUnwrap(PDFDocumentRef(data: moved).page(at: 1))).userToPage
            XCTAssertEqual(CGPoint(x: points[0], y: points[1]).applying(map), CGPoint(x: 17, y: 21))
            XCTAssertEqual(CGPoint(x: points[2], y: points[3]).applying(map), CGPoint(x: 39, y: 44))
            _ = try await PDFMetalDocument(data: moved).render(page: 1, pixels: CGSize(width: 80, height: 60))
            let revision = await editor.revision
            do {
                try await move(CGSize(width: -100, height: 0))
                XCTFail("Out of page movement succeeded")
            } catch is PDFUnsupported {}
            let unchanged = await editor.revision
            XCTAssertEqual(unchanged, revision)
            await editor.undo()
            let restored = await editor.data
            XCTAssertEqual(restored, before)
        }
    }

    @MainActor func testHostedSaveAndStaleWindow() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try fixture("").write(to: url)
        let access = PDFViewerFileAccess {
            try Data(contentsOf: url)
        } write: { previous, edited, count in
            guard try Data(contentsOf: url) == previous, try PDFReadingDocument(data: edited).count == count else {
                throw PDFUnsupported("stale file")
            }
            try edited.write(to: url, options: .atomic)
        }
        let first = ViewerModel()
        let stale = ViewerModel()
        await first.open(url, initial: 1, access: access)
        await stale.open(url, initial: 1, access: access)
        XCTAssertFalse(first.canWrite)
        func edit(_ model: ViewerModel) async throws {
            model.organize(.insertBlank)
            for _ in 0..<500 where model.operation { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(model.canWrite && model.dirty)
        }
        try await edit(first)
        let dirtyID = first.current?.id
        await first.open(url, initial: 1, access: access)
        XCTAssertEqual(first.current?.id, dirtyID)
        XCTAssertTrue(first.dirty)
        await first.save()
        XCTAssertFalse(first.canWrite || first.dirty)
        try await edit(first)
        await first.save()
        let reopened = try await ViewerRevision.open(url, access: access)
        XCTAssertEqual(reopened.reader.count, 3)
        try await edit(stale)
        await stale.save()
        XCTAssertTrue(stale.dirty && stale.canWrite)
        XCTAssertNotNil(stale.error)
        XCTAssertEqual(try Data(contentsOf: url), reopened.copy.data)
    }

    func testPageLZWDictionaryResetAndWidth() throws {
        func encode(_ codes: [Int], change: Int) -> Data {
            var data = Data(), value = 0, bits = 0, emitted = 0
            for code in codes {
                let width = emitted >= 255 - change ? 10 : 9
                value = value << width | code
                bits += width
                if code == 256 { emitted = 0 } else { emitted += 1 }
                while bits >= 8 {
                    bits -= 8
                    data.append(UInt8(truncatingIfNeeded: value >> bits))
                    value &= (1 << bits) - 1
                }
            }
            if bits > 0 { data.append(UInt8(value << (8 - bits))) }
            return data
        }
        for change in 0...1 {
            let bytes = encode([256] + Array(repeating: 65, count: 260) + [256, 66, 258, 257], change: change)
            XCTAssertEqual(try bytes.decodePageLZW(earlyChange: change, limit: 263),
                           Data(repeating: 65, count: 260) + Data("BBB".utf8))
            XCTAssertThrowsError(try bytes.decodePageLZW(earlyChange: change, limit: 262))
            XCTAssertThrowsError(try bytes.dropLast().decodePageLZW(earlyChange: change, limit: 263))
        }
    }

    func testObjectStoreContentFiltersAndBoundaries() throws {
        let split = try PDFReadingSnapshot(data: fixture("BT /G 1", continuation: "2 Tf ET"))
        let page = try XCTUnwrap(split.documentRef?.page(at: 1))
        XCTAssertEqual(try page.dictionary.pageContent(), Data("BT /G 12 Tf ET".utf8))
        XCTAssertNotNil(split.documentRef)
        let native = try XCTUnwrap(PDFDocumentRef(data: fixture("BT /G 10 Tf 20 30 Td (Hi) Tj ET",
                                                                baseFont: "Helvetica")).page(at: 1))
        XCTAssertEqual(try PDFReadingPage.nativeText(on: native).text, "Hi")
        XCTAssertEqual(try PageProgram(page: native, geometry: PageGeometry(native)).glyphs.count, 2)
        func filtered(_ hex: String) throws -> Data {
            let stream = "<< /Filter [/ASCIIHexDecode /RunLengthDecode] /Length \(hex.utf8.count) >>\nstream\n\(hex)\nendstream"
            var data = fixture("", extraObjects: [stream])
            let range = try XCTUnwrap(data.range(of: Data("/Contents 4 0 R ".utf8)))
            data.replaceSubrange(range, with: "/Contents 10 0 R".utf8)
            return try XCTUnwrap(PDFDocumentRef(data: data).page(at: 1)).dictionary.pageContent()
        }
        XCTAssertEqual(try filtered("0271205180>"), Data("q Q".utf8))
        XCTAssertThrowsError(try filtered("02712051>"))
    }

    func testNativeFieldHierarchyAndAnnotationReading() throws {
        let data = fixture("", rotation: 90, annotation: "/Annots [11 0 R 12 0 R 13 0 R 14 0 R]",
            catalog: "/AcroForm << /Fields [10 0 R 12 0 R] >>", extraObjects: [
                "<< /FT /Ch /T (group) /Opt [[(a)(Alpha)] [(b)(Beta)]] /V (b) /I [1] /Kids [11 0 R] >>",
                "<< /Subtype /Widget /Parent 10 0 R /T (child) /Rect [18 20 38 30] >>",
                "<< /Subtype /Widget /FT /Tx /Ff 8192 /V (private) /Contents (private) /Rect [10 20 30 30] >>",
                "<< /Subtype /Text /NM (note) /T (Author) /Contents (hello) /Rect [12 20 35 30] /Popup 14 0 R >>",
                "<< /Subtype /Popup /Parent 13 0 R /Open true /Rect [16 20 48 55] >>"])
        let doc = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(doc.page(at: 0))
        let marks = try XCTUnwrap(page.pageRef?.readAnnotations())
        XCTAssertEqual(marks.map(\.id), [0, 1, 2])
        XCTAssertEqual(marks[0].field?.name, "group.child")
        XCTAssertEqual(marks[0].field?.choice?.labels, ["Beta"])
        XCTAssertEqual(marks[0].bounds, CGRect(x: 10, y: 10, width: 10, height: 20))
        XCTAssertNil(marks[1].field?.value)
        XCTAssertNil(marks[1].contents)
        XCTAssertEqual(marks[2].identifier, "note")
        XCTAssertTrue(marks[2].popupIsOpen)
        XCTAssertTrue(doc.allowsFormFieldEntry)
        XCTAssertNotNil(page.reader.documentRef)
        let cyclic = fixture("", annotation: "/Annots [10 0 R]",
            extraObjects: ["<< /Subtype /Widget /FT /Tx /Parent 10 0 R /Rect [10 20 30 30] >>"])
        let malformed = try XCTUnwrap(PDFDocument(data: cyclic))
        XCTAssertFalse(malformed.allowsFormFieldEntry)
        XCTAssertThrowsError(try malformed.documentRef?.page(at: 1)?.readAnnotations())
    }

    func testObjectStoreDocumentAndPageReferences() throws {
        var data = fixture("", second: "", branches: true,
                           catalog: "/PageLabels << /Kids [14 0 R] >>",
                           extraObjects: ["<< /Nums [0 << /S /r /P <FEFF7B2C> >> 1 << /S /D /St 12 >>] >>"])
        let root = try XCTUnwrap(data.range(of: Data("/Root 1 0 R".utf8), options: .backwards))
        data.insert(contentsOf: Data(" /Info << /Title (A\\050B\\051) /CreationDate (D:19700101080000+08'00') >>".utf8),
                    at: root.upperBound)
        let document = try XCTUnwrap(PDFDocument(data: data))
        let reference: PDFDocumentRef = try XCTUnwrap(document.documentRef)
        let page = try XCTUnwrap(document.page(at: 0))
        let first: PDFPageRef = try XCTUnwrap(page.pageRef)
        XCTAssertTrue(first === reference.page(at: 1))
        XCTAssertTrue(first.document === reference)
        XCTAssertNil(reference.page(at: Int.min))
        XCTAssertNil(reference.page(at: 3))
        XCTAssertEqual(reference.catalog["Pages"]?["Kids"]?[0]?["Count"]?.integer, 1)
        XCTAssertEqual(document.majorVersion, 1)
        XCTAssertEqual(document.minorVersion, 7)
        XCTAssertEqual(document.pageCount, 2)
        XCTAssertEqual(page.bounds(for: .cropBox), CGRect(x: 8, y: 10, width: 80, height: 60))
        XCTAssertEqual(page.rotation, 90)
        XCTAssertEqual(page.label, "第i")
        XCTAssertEqual(document.page(at: 1)?.label, "12")
        XCTAssertEqual(document.documentAttributes?["Title"] as? String, "A(B)")
        XCTAssertEqual(document.documentAttributes?["CreationDate"] as? Date, Date(timeIntervalSince1970: 0))
        XCTAssertEqual(try PageGeometry(first).size, CGSize(width: 60, height: 80))
        XCTAssertNotNil(page.reader.documentRef)
        page.rotation = 180
        XCTAssertEqual(first.rotationAngle, 90)
        XCTAssertEqual(page.pageRef?.rotationAngle, 180)
        XCTAssertFalse(page.pageRef === first)
    }

    func testObjectStoreRejectsInvalidPageTrees() throws {
        let input = fixture("")
        for (old, new) in [("/Count 1", "/Count 2"), ("[3 0 R]", "[2 0 R]")] {
            var broken = input
            broken.replaceSubrange(try XCTUnwrap(input.range(of: Data(old.utf8))), with: new.utf8)
            XCTAssertThrowsError(try PDFDocumentRef(data: broken))
            XCTAssertNil(PDFDocument(data: broken))
        }
    }

    func testDocumentAPIUsesUTF16AndPageIdentity() throws {
        let stream = "BT /G 10 Tf 16 50 Td /Span << /ActualText <FEFFD83DDE00> >> BDC (A) Tj EMC (Hi) Tj ET"
        let source = fixture(stream, rotation: 270, second: "BT /G 10 Tf 16 50 Td (Hi) Tj ET", baseFont: "Helvetica")
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let first = try XCTUnwrap(doc.page(at: 0))
        let other = try XCTUnwrap(PDFDocument(data: source))
        let foreign = try XCTUnwrap(other.page(at: 0))
        XCTAssertNil(doc.page(at: -1))
        XCTAssertNil(doc.page(at: Int.max))
        XCTAssertEqual(doc.index(for: foreign), NSNotFound)
        XCTAssertNil(doc.selection(from: first, atCharacterIndex: 0, to: foreign, atCharacterIndex: 1))
        XCTAssertEqual(first.string, "😀Hi")
        XCTAssertEqual(first.numberOfCharacters, 4)
        XCTAssertEqual(first.characterBounds(at: 0), first.characterBounds(at: 1))
        XCTAssertNil(first.selection(for: NSRange(location: 1, length: Int.max)))
        let matches = doc.findString("hi", withOptions: [.caseInsensitive, .backwards])
        XCTAssertEqual(matches.count, 2)
        XCTAssertTrue(matches.first?.pages.first === doc.page(at: 1))
        XCTAssertEqual(matches.last?.range(at: 0, on: first), NSRange(location: 2, length: 2))
        XCTAssertEqual(matches.last?.bounds(for: foreign), .zero)
        let mark = PDFAnnotation(bounds: CGRect(x: 30, y: 30, width: 16, height: 16), forType: .text,
                                 withProperties: [PDFAnnotationKey.contents: "Note"])
        first.addAnnotation(mark)
        first.addAnnotation(mark)
        foreign.addAnnotation(mark)
        XCTAssertTrue(foreign.annotations.isEmpty)
        XCTAssertEqual(first.annotations.count, 1)
        let copy = try XCTUnwrap(PDFDocument(data: doc.serialized()))
        XCTAssertEqual(copy.page(at: 0)?.annotations.first?.contents, "Note")
        first.removeAnnotation(mark)
        XCTAssertEqual(doc.dataRepresentation(), source)
    }

    func testDisplayModePageGroups() throws {
        for mode in PDFDisplayMode.allCases {
            for count in 1...10 {
                for cover in [false, true] {
                    let stops = mode.pageStops(pageCount: count, displaysAsBook: cover)
                    let rows = try (0..<stops.count).map { try XCTUnwrap(stops.pages(inRow: $0)) }
                    XCTAssertEqual(rows.flatMap { $0 }, Array(0..<count))
                    XCTAssertNil(stops.pages(inRow: -1))
                    XCTAssertNil(stops.pages(inRow: rows.count))
                    for (i, row) in rows.enumerated() {
                        let pair = mode.showsSpread && !(cover && i == 0)
                        XCTAssertEqual(row.count, pair ? min(2, count - row.lowerBound) : 1)
                        for page in row {
                            XCTAssertEqual(stops.stop(for: page), i)
                            XCTAssertEqual(stops.nextPage(from: page, forward: true), rows.indices.contains(i + 1) ? rows[i + 1].lowerBound : nil)
                            XCTAssertEqual(stops.nextPage(from: page, forward: false), i > 0 ? rows[i - 1].lowerBound : nil)
                        }
                    }
                }
            }
        }
    }

    func testTaggedFormAndPageHaveIndependentIdentifiers() throws {
        let source = fixture("""
            /P << /MCID 0 >> BDC BT /F 8 Tf 12 50 Td (Page) Tj ET EMC
            /Fm Do
            """, form: "/P << /MCID 0 /ActualText (Form) >> BDC BT /F 6 Tf 1 3 Td (A) Tj ET EMC",
            catalog: "/StructTreeRoot 10 0 R", baseFont: "Helvetica", extraObjects: [
                "<< /Type /StructTreeRoot /K 11 0 R >>",
                "<< /Type /StructElem /S /P /Pg 3 0 R /P 10 0 R /K [<< /Type /MCR /Stm 5 0 R /MCID 0 >> 0] >>"
            ])
        let snapshot = try PDFReadingSnapshot(data: source)
        let page = try snapshot.text(1)
        XCTAssertNotNil(snapshot.documentRef)
        let runs = try XCTUnwrap(page.taggedRuns)
        XCTAssertEqual(runs.map { (page.text as NSString).substring(with: NSRange($0.range)) }, ["Form", "Page"])
        XCTAssertEqual(Set(runs.map(\.paragraph)).count, 1)
    }

    func testTaggedReadingOrderWithArtifactsAndInvalidMappings() throws {
        let content = """
        /Caption << /MCID 0 >> BDC BT /F 8 Tf 12 58 Td (Caption) Tj ET EMC
        /Artifact BMC BT /F 8 Tf 12 44 Td (Header) Tj ET EMC
        /P << /MCID 1 >> BDC BT /F 8 Tf 12 28 Td (Body) Tj ET EMC
        """
        func tagged(_ ids: String, extra: String = "") -> Data {
            fixture(content + extra, catalog: "/StructTreeRoot 10 0 R", baseFont: "Helvetica", extraObjects: [
                "<< /Type /StructTreeRoot /K [\(ids)] /RoleMap << /BodyText /P >> >>",
                "<< /Type /StructElem /S /BodyText /Pg 3 0 R /P 10 0 R /K 1 >>",
                "<< /Type /StructElem /S /Caption /Pg 3 0 R /P 10 0 R /K << /Type /MCR /MCID 0 >> >>"
            ])
        }
        let data = tagged("11 0 R 12 0 R")
        let page = try PDFReadingSnapshot(data: data).text(1)
        let raw = page.text as NSString
        let runs = try XCTUnwrap(page.taggedRuns)
        XCTAssertEqual(runs.map { raw.substring(with: NSRange($0.range)) }, ["Body", "Caption"])
        XCTAssertEqual(Set(runs.map(\.paragraph)).count, 2)
        XCTAssertTrue(page.text.hasPrefix("Caption"))
        XCTAssertTrue(page.text.contains("Header"))
        for bad in [tagged("11 0 R"), tagged("11 0 R 12 0 R 11 0 R"),
                    tagged("11 0 R 12 0 R", extra: " BT /F 8 Tf 12 14 Td (Extra) Tj ET")] {
            let fallback = try PDFReadingSnapshot(data: bad).text(1)
            XCTAssertNil(fallback.taggedRuns)
            XCTAssertTrue(fallback.text.contains("Caption"))
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("tagged-order.pdf"))
        }
    }

    func testAttributedSelectionKeepsPageLocalLinks() throws {
        let data = fixture(
            "BT /F 8 Tf 12 54 Td (AB) Tj ET",
            annotation: "/Annots [<< /Subtype /Link /Rect [11 49 28 64] /A << /S /URI /URI (https://example.com/a) >> >>]",
            second: "BT /F 8 Tf 12 54 Td (CD) Tj ET", baseFont: "Helvetica-BoldOblique")
        let doc = try XCTUnwrap(PDFCore.PDFDocument(data: data))
        let first = try XCTUnwrap(doc.page(at: 0))
        let last = try XCTUnwrap(doc.page(at: 1))
        let selection = doc.selection(from: first, atCharacterIndex: 1, to: last, atCharacterIndex: 0)
        let text = try XCTUnwrap(selection?.attributedString)
        XCTAssertEqual(text.string, "B\u{c}C")
        guard text.length == 3 else { return }
        XCTAssertEqual(text.attribute(.link, at: 0, effectiveRange: nil) as? URL, URL(string: "https://example.com/a"))
        XCTAssertNil(text.attribute(.link, at: 2, effectiveRange: nil))
        XCTAssertNotNil(text.attribute(.font, at: 2, effectiveRange: nil))
    }

    func testPageAreasRespectImageTransformClipAndOverlappingText() throws {
        let stream = """
        q 10 15 30 50 re W n 30 0 10 25 15 20 cm /Im Do Q
        BT /G 10 Tf 16 50 Td (ABC) Tj ET
        """
        for angle in [0, 90, 180, 270] {
            let doc = try XCTUnwrap(PDFDocument(data: fixture(stream, rotation: angle, baseFont: "Helvetica")))
            let page = try XCTUnwrap(doc.page(at: 0))
            XCTAssertEqual(page.areas(at: .init(x: 28, y: 32)), [.pageArea, .imageArea])
            XCTAssertEqual(page.areas(at: .init(x: 17, y: 42)), .pageArea)
            XCTAssertEqual(page.areas(at: .init(x: 44, y: 32)), .pageArea)
            let link = PDFAnnotation(bounds: CGRect(x: 15, y: 47, width: 22, height: 14), forType: .link)
            page.addAnnotation(link)
            XCTAssertEqual(page.areas(at: .init(x: 18, y: 53)), [.pageArea, .textArea, .annotationArea, .linkArea])
            link.shouldDisplay = false
            XCTAssertEqual(page.areas(at: .init(x: 18, y: 53)), [.pageArea, .textArea])
        }
    }

    func testMarginDragUsesLineBoundariesWithoutChangingHitTesting() throws {
        let stream = "BT /G 10 Tf 16 50 Td (ABC) Tj 0 -25 Td (ABCDEFGH) Tj ET"
        for angle in [0, 90, 180, 270] {
            let doc = try XCTUnwrap(PDFDocument(data: fixture(stream, rotation: angle, second: stream, baseFont: "Helvetica")))
            let first = try XCTUnwrap(doc.page(at: 0))
            let last = try XCTUnwrap(doc.page(at: 1))
            let leading = CGPoint(x: 9, y: 52), trailing = CGPoint(x: 85, y: 52)
            let bottom = CGPoint(x: 85, y: 27)
            XCTAssertEqual(first.characterIndex(at: trailing), NSNotFound)
            XCTAssertNil(first.selectionForWord(at: trailing))
            XCTAssertNil(doc.selection(from: first, at: trailing, to: first, at: trailing))
            XCTAssertEqual(doc.selection(from: first, at: leading, to: first, at: trailing)?.string, "ABC")
            XCTAssertEqual(doc.selection(from: first, at: trailing, to: first, at: leading)?.string, "ABC")
            XCTAssertEqual(doc.selection(from: first, at: leading, to: first, at: bottom)?.string, first.string)
            XCTAssertEqual(doc.selection(from: first, at: leading, to: last, at: trailing)?.string, first.string! + "\nABC")
            XCTAssertEqual(doc.selection(from: last, at: trailing, to: first, at: leading)?.string, first.string! + "\nABC")
            XCTAssertNil(doc.selection(from: first, at: CGPoint(x: CGFloat.nan, y: 0), to: last, at: leading))
        }
    }

    func testIndexedSelectionPreservesUTF16GapsAndPartialClusters() throws {
        let content = """
        BT /G 10 Tf 16 50 Td
        /Span << /ActualText <FEFF0065> >> BDC (A) Tj EMC
        /Span << /ActualText <FEFF0301> >> BDC (B) Tj EMC
        /Span << /ActualText <FEFFD83DDE00> >> BDC (C) Tj EMC
        0 -20 Td /Span << /ActualText <FEFF00660069> >> BDC (D) Tj EMC
        12 0 Td (Z) Tj ET
        """
        for rotation in [0, 90, 180, 270] {
            let doc = try XCTUnwrap(PDFDocument(data: fixture(content, rotation: rotation, baseFont: "Helvetica")))
            let page = try XCTUnwrap(doc.page(at: 0))
            let text = try page.readingPage()
            XCTAssertEqual(text.text, "e\u{301}😀\nfi Z")
            XCTAssertEqual(page.numberOfCharacters, 9)
            XCTAssertEqual(text.clusters.map(\.utf16), [0..<2, 2..<4, 5..<7, 8..<9])
            XCTAssertEqual(text.clusters.map(\.utf8), [0..<3, 3..<7, 8..<10, 11..<12])
            XCTAssertEqual(text.clusters.first?.quads.count, 2)
            for gap in [4, 7] {
                XCTAssertEqual(page.characterBounds(at: gap), .zero)
                XCTAssertThrowsError(try text.passage(utf16: [gap..<(gap + 1)]))
            }
            for offset in [0, 2, 5] {
                let bounds = page.characterBounds(at: offset)
                XCTAssertFalse(bounds.isEmpty)
                XCTAssertEqual(bounds, page.characterBounds(at: offset + 1))
            }
            let words = try text.passage(utf16: [0..<2, 2..<4, 5..<6, 6..<7, 8..<9])
            XCTAssertEqual(words.map(\.text), ["e\u{301}", "😀", "f", "i", "Z"])
            XCTAssertEqual(words[2].quads.first?.topLeft, words[3].quads.first?.topLeft)
            XCTAssertThrowsError(try text.passage(utf16: [2..<3]))
            XCTAssertThrowsError(try text.passage(utf16: [3..<4]))
            XCTAssertThrowsError(try text.passage(utf16: [0..<3]))
            let all = try XCTUnwrap(page.selection(for: NSRange(0..<9)))
            XCTAssertEqual(all.selectionsByLine().map { $0.range(at: 0, on: page) }, [NSRange(0..<4), NSRange(5..<9)])
            for start in 0..<9 {
                var box = CGRect.null
                for end in (start + 1)...9 {
                    let glyph = page.characterBounds(at: end - 1)
                    if !glyph.isEmpty { box = box.union(glyph) }
                    let part = try XCTUnwrap(page.selection(for: NSRange(start..<end)))
                    XCTAssertEqual(part.bounds(for: page), box.isNull ? .zero : box)
                }
            }
        }
    }

    func testPointSelectionPreservesWholeClustersInBothDirections() throws {
        let firstText = "BT /G 10 Tf 16 45 Td /Span << /ActualText <FEFF00660069> >> BDC (A) Tj EMC ET"
        let lastText = "BT /G 10 Tf 16 35 Td /Span << /ActualText <FEFFD83DDE00> >> BDC (B) Tj EMC ET"
        for angle in [0, 90, 180, 270] {
            let bytes = fixture(firstText, rotation: angle, second: lastText, baseFont: "Helvetica")
            let doc = try XCTUnwrap(PDFDocument(data: bytes))
            let first = try XCTUnwrap(doc.page(at: 0))
            let last = try XCTUnwrap(doc.page(at: 1))
            func center(_ page: PDFPage) -> CGPoint {
                let bounds = page.characterBounds(at: 0)
                return CGPoint(x: bounds.midX, y: bounds.midY)
            }
            let a = center(first), b = center(last)
            XCTAssertEqual(doc.selection(from: first, at: a, to: first, at: a)?.string, "fi")
            XCTAssertEqual(doc.selection(from: last, at: b, to: last, at: b)?.string, "😀")
            for selection in [doc.selection(from: first, at: a, to: last, at: b),
                              doc.selection(from: last, at: b, to: first, at: a)] {
                let selected = try XCTUnwrap(selection)
                XCTAssertEqual(selected.string, "fi\n😀")
                XCTAssertEqual(selected.range(at: 0, on: last), NSRange(0..<2))
                XCTAssertEqual(selected.highlightQuads(on: first).count, 1)
                XCTAssertEqual(selected.highlightQuads(on: last).count, 1)
            }
        }
    }

    func testSelectionBandsRespectSlantAndDisjointRanges() throws {
        let bytes = fixture("BT /G 10 Tf 1 0.5 0 1 16 30 Tm (ABC) Tj ET", baseFont: "Helvetica")
        let doc = try XCTUnwrap(PDFDocument(data: bytes))
        let page = try XCTUnwrap(doc.page(at: 0))
        let selected = try XCTUnwrap(page.selection(for: NSRange(0..<1)))
        selected.add(try XCTUnwrap(page.selection(for: NSRange(2..<3))))
        let bands = selected.highlightQuads(on: page)
        XCTAssertEqual(bands.count, 2)
        let a = page.characterBounds(at: 0)
        let corner = CGPoint(x: a.minX + 0.05, y: a.maxY - 0.05)
        XCTAssertFalse(bands[0].contains(.init(x: corner.x, y: corner.y)))
        XCTAssertEqual(page.characterIndex(at: corner), NSNotFound)
        let b = page.characterBounds(at: 1)
        XCTAssertFalse(bands.contains { $0.contains(.init(x: b.midX, y: b.midY)) })
        XCTAssertEqual(page.characterIndex(at: CGPoint(x: b.midX, y: b.midY)), 1)
    }

    func testSelectionMutationAndDirectionalFind() throws {
        let stream = "BT /G 10 Tf 16 50 Td (abc abc) Tj ET"
        let bytes = fixture(stream, second: stream, baseFont: "Helvetica")
        let doc = try XCTUnwrap(PDFDocument(data: bytes))
        let other = try XCTUnwrap(PDFDocument(data: bytes))
        let first = try XCTUnwrap(doc.page(at: 0))
        let last = try XCTUnwrap(doc.page(at: 1))
        let foreign = try XCTUnwrap(other.selectionForEntireDocument)
        let selected = PDFSelection(document: doc)
        selected.add(foreign)
        XCTAssertTrue(selected.pages.isEmpty)
        XCTAssertNil(doc.findString("abc", fromSelection: foreign, withOptions: []))
        selected.add([try XCTUnwrap(last.selection(for: NSRange(0..<3))),
                      try XCTUnwrap(first.selection(for: NSRange(5..<7))),
                      try XCTUnwrap(first.selection(for: NSRange(4..<5)))])
        selected.add(selected)
        XCTAssertEqual(selected.pages, [first, last])
        XCTAssertEqual(selected.numberOfTextRanges(on: first), 1)
        XCTAssertEqual(selected.string, "abc\nabc")
        let previous = try XCTUnwrap(doc.findString("ABC", fromSelection: selected, withOptions: [.caseInsensitive, .backwards]))
        let next = try XCTUnwrap(doc.findString("abc", fromSelection: selected, withOptions: []))
        XCTAssertEqual(previous.range(at: 0, on: first), NSRange(0..<3))
        XCTAssertEqual(next.range(at: 0, on: last), NSRange(4..<7))
        let copy = try XCTUnwrap(selected.copy() as? PDFSelection)
        copy.extend(atStart: -4)
        XCTAssertEqual(copy.string, "bc")
        copy.extend(atStart: Int.max)
        copy.extend(atEnd: Int.max)
        XCTAssertEqual(copy.string, "abc abc\nabc abc")
        copy.extend(atEnd: Int.min)
        XCTAssertNil(copy.string)
        XCTAssertEqual(selected.string, "abc\nabc")
        selected.extendForLineBoundaries()
        XCTAssertEqual(selected.string, doc.selectionForEntireDocument?.string)
        XCTAssertEqual(selected.selectionsByLine().count, 2)
    }

    func testDocumentAPINavigationEdits() throws {
        let source = fixture("", annotation: "/Annots [<< /Subtype /Link /Dest /last /Rect [12 12 44 44] >>]",
            second: "", catalog: """
            /Dests << /last [10 0 R /FitH 42] >>
            /Outlines << /First << /Title (Top) /Dest /last /Count -1
                /First << /Title (Child) /Dest [3 0 R /XYZ 20 50 1.5] >> >> >>
            """)
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let root = try XCTUnwrap(doc.outlineRoot)
        let chapter = try XCTUnwrap(root.child(at: 0))
        let section = try XCTUnwrap(chapter.child(at: 0))
        let first = try XCTUnwrap(doc.page(at: 0))
        let link = try XCTUnwrap(first.annotations.first)
        XCTAssertTrue(link.destination?.page === doc.page(at: 1))
        XCTAssertFalse(chapter.isOpen)
        XCTAssertEqual(section.destination?.zoom, 1.5)
        XCTAssertEqual(try doc.serialized(), source)
        chapter.label = "Renamed"
        section.destination = PDFDestination(page: first, at: CGPoint(x: 28, y: 40))
        section.destination?.zoom = 2
        link.url = URL(string: "https://example.org/next")
        let result = try doc.serialized()
        XCTAssertTrue(String(decoding: result.dropFirst(source.count), as: UTF8.self).contains("/Dest /last"))
        let saved = try XCTUnwrap(PDFDocument(data: result))
        let top = try XCTUnwrap(saved.outlineRoot?.child(at: 0))
        XCTAssertEqual(top.label, "Renamed")
        XCTAssertFalse(top.isOpen)
        XCTAssertTrue(top.destination?.page === saved.page(at: 1))
        XCTAssertEqual(top.child(at: 0)?.destination?.zoom, 2)
        XCTAssertEqual(top.child(at: 0)?.destination?.point, CGPoint(x: 28, y: 40))
        XCTAssertEqual(saved.page(at: 0)?.annotations.first?.url, link.url)
        chapter.removeFromParent()
        section.insertChild(chapter, at: 0)
        XCTAssertNil(chapter.parent)
        section.removeFromParent()
        root.insertChild(section, at: 0)
        XCTAssertEqual(PDFDocument(data: try doc.serialized())?.outlineRoot?.child(at: 0)?.label, "Child")
        section.destination = PDFDestination(page: try XCTUnwrap(saved.page(at: 0)), at: .zero)
        XCTAssertThrowsError(try doc.serialized())
        doc.outlineRoot = nil
        XCTAssertNil(PDFDocument(data: try doc.serialized())?.outlineRoot)
    }

    func testDocumentAPISampleSaveAndReopen() throws {
        PDFMetalDocument.installPageDrawing()
        func preview(_ page: PDFPage) throws -> Data {
            let side = 768
            let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let rect = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox))
            let scale = CGFloat(side) / max(rect.width, rect.height)
            context.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: context)
            return Data(bytes: try XCTUnwrap(context.data), count: side * side * 4)
        }

        let env = ProcessInfo.processInfo.environment
        guard let source = env["PDF_PRINT_SAMPLES"], let output = env["PDF_PRINT_OUTPUT"] else { return }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: source),
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "pdf" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let original = try Data(contentsOf: file)
            let document = try XCTUnwrap(PDFDocument(url: file))
            let first = try XCTUnwrap(document.page(at: 0))
            let text = try XCTUnwrap(first.string)
            let query = try XCTUnwrap(text.split(whereSeparator: \.isWhitespace).first.map { String($0.prefix(6)) })
            let match = try XCTUnwrap(document.findString(query, withOptions: []).first)
            XCTAssertEqual(match.string, query)
            let cursor = try XCTUnwrap(document.findString(query, fromSelection: nil, withOptions: []))
            XCTAssertEqual(cursor.range(at: 0, on: first), match.range(at: 0, on: first))
            let selected = PDFSelection(document: document)
            selected.add([match, cursor])
            XCTAssertEqual(selected.string, query)
            XCTAssertEqual(selected.numberOfTextRanges(on: first), 1)
            XCTAssertTrue(match.pages.first === first)
            let annotation = PDFAnnotation(bounds: match.bounds(for: first), forType: .highlight, withProperties: nil)
            annotation.contents = "API 批注"
            let before = try preview(first)
            first.addAnnotation(annotation)
            let annotated = try preview(first)
            XCTAssertNotEqual(before, annotated)
            let root = document.outlineRoot ?? PDFOutline()
            let count = root.numberOfChildren
            let chapter = PDFOutline()
            chapter.label = "API 目录"
            chapter.destination = PDFDestination(page: first, at: annotation.bounds.origin)
            root.insertChild(chapter, at: count)
            document.outlineRoot = root
            let target = URL(fileURLWithPath: output).appendingPathComponent("client-" + file.lastPathComponent)
            XCTAssertTrue(document.write(to: target))
            let reopened = try XCTUnwrap(PDFDocument(url: target))
            XCTAssertEqual(reopened.pageCount, document.pageCount)
            let saved = try XCTUnwrap(reopened.page(at: 0))
            XCTAssertEqual(try preview(saved), annotated)
            saved.displaysAnnotations = false
            first.displaysAnnotations = false
            XCTAssertEqual(try preview(saved), try preview(first))
            XCTAssertEqual(reopened.page(at: 0)?.string, text)
            XCTAssertEqual(reopened.page(at: 0)?.annotations.last?.contents, annotation.contents)
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertEqual(reopened.outlineRoot?.numberOfChildren, count + 1)
            let added = try XCTUnwrap(reopened.outlineRoot?.child(at: count))
            XCTAssertEqual(added.label, chapter.label)
            XCTAssertTrue(added.destination?.page === reopened.page(at: 0))
            let mark = try XCTUnwrap(saved.annotations.last)
            let originalQuads = try XCTUnwrap(mark.quadrilateralPoints)
            XCTAssertEqual(originalQuads.count, 4)
            let crop = saved.bounds(for: .cropBox)
            let targetBox = mark.bounds.offsetBy(dx: mark.bounds.midX < crop.midX ? 4 : -4,
                                                dy: mark.bounds.midY < crop.midY ? 3 : -3)
            mark.bounds = targetBox
            mark.contents = "移动后批注"
            let movedURL = URL(fileURLWithPath: output).appendingPathComponent("translated-" + file.lastPathComponent)
            XCTAssertTrue(reopened.write(to: movedURL))
            let moved = try XCTUnwrap(PDFDocument(url: movedURL))
            let movedPage = try XCTUnwrap(moved.page(at: 0))
            let movedMark = try XCTUnwrap(movedPage.annotations.last)
            XCTAssertEqual(movedMark.bounds.minX, targetBox.minX, accuracy: 0.00001)
            XCTAssertEqual(movedMark.bounds.minY, targetBox.minY, accuracy: 0.00001)
            XCTAssertEqual(movedMark.contents, mark.contents)
            XCTAssertEqual(movedMark.quadrilateralPoints?.count, 4)
            XCTAssertNotEqual(try preview(movedPage), annotated)
            XCTAssertEqual(movedPage.string, text)
            XCTAssertEqual(try Data(contentsOf: file), original)
            let beforeColor = try preview(movedPage)
            movedMark.color = .red
            let styledURL = URL(fileURLWithPath: output).appendingPathComponent("restyled-" + file.lastPathComponent)
            XCTAssertTrue(moved.write(to: styledURL))
            let styled = try XCTUnwrap(PDFDocument(url: styledURL))
            let styledPage = try XCTUnwrap(styled.page(at: 0))
            let styledMark = try XCTUnwrap(styledPage.annotations.last)
            XCTAssertEqual(styledMark.contents, movedMark.contents)
            XCTAssertEqual(styledMark.bounds, movedMark.bounds)
            XCTAssertEqual(styledMark.quadrilateralPoints, movedMark.quadrilateralPoints)
            XCTAssertNotEqual(try preview(styledPage), beforeColor)
            XCTAssertEqual(styledPage.string, text)
            XCTAssertEqual(try Data(contentsOf: file), original)
            print("Verified Swift document API", file.lastPathComponent, document.pageCount)
        }
    }

    @MainActor func testPublicShapeRedrawKeepsDiscussionAndOriginalMetadata() async throws {
        let list = "/Annots [12 0 R 13 0 R 14 0 R]"
        for kind in ["Square", "Circle"] {
            let data = fixture("", annotation: list, second: "", secondAnnotation: list, extraObjects: [
                "<< /Subtype /\(kind) /Rect [10 12 25 27] /Contents (Root) /Popup 13 0 R /T (Ada) /NM (a1) /CA 0.6 /BS << /W 2 >> >>",
                "<< /Subtype /Popup /Parent 12 0 R /Rect [30 40 64 66] >>",
                "<< /Subtype /Text /IRT 12 0 R /Contents (Reply) /Rect [30 32 44 46] >>"
            ])
            let doc = try XCTUnwrap(PDFDocument(data: data))
            let mark = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
            mark.bounds = CGRect(x: 12, y: 14, width: 28, height: 21)
            mark.color = .red
            mark.contents = "Updated"
            let bytes = try doc.serialized()
            let reader = try PDFReadingDocument(data: bytes)
            for n in 1...2 {
                let items = try await reader.annotations(n)
                XCTAssertEqual(items.map(\.contents), [n == 1 ? "Updated" : "Root", "Reply"])
                XCTAssertNotNil(items.first?.popupBounds)
                XCTAssertEqual(items.last?.replyTo, 0)
            }
            let saved = try XCTUnwrap(PDFDocument(data: bytes))
            let page = try XCTUnwrap(saved.page(at: 0))
            XCTAssertEqual(page.annotations.first?.bounds, mark.bounds)
            let entries = try XCTUnwrap(PDFCoreTests.list(XCTUnwrap(page.oraclePage?.dictionary), "Annots"))
            var raw: CGPDFDictionaryRef?
            XCTAssertTrue(CGPDFArrayGetDictionary(entries, 0, &raw))
            let fields = try XCTUnwrap(raw)
            XCTAssertEqual(PDFCoreTests.string(fields, "T"), "Ada")
            XCTAssertEqual(PDFCoreTests.string(fields, "NM"), "a1")
            var alpha: CGFloat = 0
            XCTAssertTrue(CGPDFDictionaryGetNumber(fields, "CA", &alpha))
            XCTAssertEqual(alpha, 0.6, accuracy: 0.00001)
            XCTAssertNotNil(dict(fields, "AP"))
            XCTAssertEqual(try integer(XCTUnwrap(dict(fields, "BS")), "W"), 2)
        }
    }

    func testPublicAnnotationMoveRejectsInvalidGeometry() throws {
        let document = try XCTUnwrap(PDFDocument(data: fixture("")))
        let page = try XCTUnwrap(document.page(at: 0))
        let box = CGRect(x: 20, y: 20, width: 20, height: 10)
        let mark = PDFAnnotation(bounds: box, forType: .highlight, withProperties: nil)
        page.addAnnotation(mark)
        mark.quadrilateralPoints = []
        XCTAssertThrowsError(try document.serialized())
        mark.quadrilateralPoints = Array(repeating: NSNumber(value: 1), count: 4)
        XCTAssertThrowsError(try document.serialized())
        mark.quadrilateralPoints = nil
        let saved = try XCTUnwrap(PDFDocument(data: document.serialized()))
        let loaded = try XCTUnwrap(saved.page(at: 0)?.annotations.first)
        loaded.bounds = box.offsetBy(dx: 1, dy: 2)
        let moved = try XCTUnwrap(PDFDocument(data: saved.serialized()))
        XCTAssertEqual(moved.page(at: 0)?.annotations.first?.bounds, loaded.bounds)
        loaded.bounds = box.offsetBy(dx: -100, dy: 0)
        XCTAssertThrowsError(try saved.serialized())
        loaded.bounds = box
        loaded.quadrilateralPoints = nil
        XCTAssertThrowsError(try saved.serialized())
    }

    @MainActor func testPasswordProtectedReadOnlySession() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        for password in ["reader", ""] {
            let options = [kCGPDFContextOwnerPassword: "owner", kCGPDFContextUserPassword: password,
                           kCGPDFContextAccessPermissions: 0] as CFDictionary
            var bounds = CGRect(x: 0, y: 0, width: 100, height: 80)
            let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &bounds, options))
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 10, y: 20, width: 25, height: 20))
            context.endPDFPage()
            context.closePDF()
            let data = try Data(contentsOf: url)
            let client = try XCTUnwrap(PDFDocument(data: data))
            if !password.isEmpty {
                XCTAssertTrue(client.isLocked)
                XCTAssertNil(client.page(at: 0))
                XCTAssertFalse(client.unlock(withPassword: "incorrect"))
                XCTAssertTrue(client.unlock(withPassword: password))
            }
            XCTAssertFalse(client.isLocked)
            XCTAssertFalse(client.allowsDocumentChanges)
            XCTAssertEqual(client.pageCount, 1)
            let page = try XCTUnwrap(client.page(at: 0))
            XCTAssertNotNil(page.pageRef)
            XCTAssertNotNil(page.reader.documentRef)
            XCTAssertThrowsError(try page.reader.text(1))
            XCTAssertNotNil(page.reader.documentRef)
            let model = ViewerModel()
            await model.open(url, initial: 1)
            if !password.isEmpty {
                XCTAssertEqual(model.unlock, .passwordRequired)
                await model.open(url, initial: 1, password: "incorrect")
                XCTAssertEqual(model.unlock, .incorrectPassword)
                await model.open(url, initial: 1, password: password)
            }
            let revision = try XCTUnwrap(model.current)
            XCTAssertNil(model.unlock)
            XCTAssertNil(revision.editor)
            XCTAssertTrue(revision.reader.isEncrypted)
            XCTAssertFalse(revision.reader.allowsCopying)
            let locked = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: data as CFData)!))
            if !locked.isUnlocked { XCTAssertTrue(password.withCString { locked.unlockWithPassword($0) }) }
            let restricted = try XCTUnwrap(PDFReadingSnapshot(data: data, password: password).documentRef?.page(at: 1))
            XCTAssertThrowsError(try PDFReadingPage.nativeWords(on: restricted))
            XCTAssertThrowsError(try restricted.contentData())
            XCTAssertThrowsError(try restricted.imageBounds())
            do { _ = try await revision.reader.text(1); XCTFail("copy permission") } catch {}
            XCTAssertThrowsError(try PDFEditingDocument(data: data))
            model.organize(.insertBlank)
            XCTAssertFalse(model.operation || model.dirty || model.canWrite)
            _ = try await revision.image(1, width: 200)
        }
    }

    private func softMaskPage(_ body: String, mode: String = "Alpha", options: String = "",
                              mask: String = "0 g 18 25 20 20 re f", rotation: Int = 0) -> Data {
        let fields = """
            /Resources << /ExtGState << /Mask << /SMask << /S /\(mode) /G 10 0 R \(options) >> >>
            /Clear << /SMask /None >> /Half << /ca .5 >> >>
            /XObject << /Layer 11 0 R /Image 8 0 R >> /Font << /F 6 0 R >> >>
            """
        func group(_ content: String) -> String {
            """
            << /Type /XObject /Subtype /Form /BBox [0 0 96 80] /Length \(content.utf8.count)
            /Group << /S /Transparency /I true /CS /\(content.contains(" rg") ? "DeviceRGB" : "DeviceGray") >> >>
            stream
            \(content)
            endstream
            """
        }
        let overlap = group("0 0 0 rg 18 25 15 20 re f 25 25 20 20 re f")
        return fixture(body, rotation: rotation, annotation: fields, baseFont: "Helvetica",
                       extraObjects: [group(mask), overlap])
    }

    @MainActor func testMeshFunctionsAndProfiles() async throws {
        let profile = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearSRGB)?.copyICCData()) as Data
        let icc = profile.map { String(format: "%02X", $0) }.joined() + ">"
        let quadratic = "<< /FunctionType 2 /Domain [0 1] /N 2 /C0 [0 0 0] /C1 [1 1 1] >>"
        let channel = "<< /FunctionType 2 /Domain [0 1] /N 2 >>"
        let array = "[\(channel) \(channel) \(channel)]"
        func sample(_ type: Int, _ function: String?, linear: Bool = false, cyan: Bool = false,
                    text: Bool = false, invalid: Bool = false) throws -> Data {
            let space = cyan ? "/DeviceCMYK" : linear ? "[/ICCBased 11 0 R]" : "/DeviceRGB"
            let decode = function != nil ? "0 1" : cyan ? "0 1 0 1 0 1 0 1" : "0 1 0 1 0 1"
            let spec = type == 5 ? "/VerticesPerRow 2" : "/BitsPerFlag 8"
            let a = function != nil ? "00" : cyan ? "FF000000" : "000000"
            let b = function != nil ? "FF" : cyan ? "FF000000" : "FFFFFF"
            var hex: String
            if type >= 6 {
                hex = "00" + "00005500AA00FF00FF55FFAAFFFFAAFF55FF00FF00AA0055"
                if type == 7 { hex += "5555AA55AAAA55AA" }
                hex += a + b + b + a
            } else {
                let f = type == 4 ? "00" : ""
                hex = "\(f)0000\(a)\(f)FF00\(b)\(f)00FF\(a)"
                if type == 5 { hex += "FFFF" + b }
            }
            let font = text ? try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")) : Data()
            let fn = function.map { "/Function " + $0 } ?? ""
            return fixture("/S sh" + (text ? " BT /F 10 Tf 18 60 Td (AB) Tj ET" : ""), annotation:
                "/Resources << /Shading << /S 10 0 R >> /Font << /F 6 0 R >> >>", font: font, extraObjects: [
                    """
                    << /ShadingType \(type) \(spec) /BitsPerCoordinate 8 /BitsPerComponent 8
                    /ColorSpace \(space) /Decode [16 80 20 60 \(decode)] \(fn)
                    /Length \(hex.count + 1) /Filter /ASCIIHexDecode >>
                    stream
                    \(hex)>
                    endstream
                    """,
                    "<< /N \(invalid ? 4 : 3) /Length \(icc.count) /Filter /ASCIIHexDecode >>\nstream\n\(icc)\nendstream"
                ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func rgb(_ bytes: Data, _ x: Int, _ y: Int) -> [UInt8] {
            let i = ((70 - y) * 3 * 240 + (x - 8) * 3) * 4
            return [bytes[i + 2], bytes[i + 1], bytes[i]]
        }
        for type in 4...7 {
            let power = try await pixels(sample(type, quadratic))
            let separate = try await pixels(sample(type, array))
            XCTAssertEqual(power, separate)
            XCTAssertEqual(Int(rgb(power, 48, 30)[0]), 64, accuracy: 2)
            let linear = try await pixels(sample(type, nil, linear: true))
            XCTAssertEqual(Int(rgb(linear, 48, 30)[0]), 188, accuracy: 3)
            if type == 4 {
                XCTAssertEqual(rgb(linear, 72, 50), [255,255,255])
                let ink = try await pixels(sample(type, nil, cyan: true))
                XCTAssertEqual(rgb(ink, 72, 50), [255,255,255])
                XCTAssertGreaterThan(Int(rgb(ink, 28, 30)[2]) - Int(rgb(ink, 28, 30)[0]), 80)
            }
        }
        let editor = try PDFEditingDocument(data: sample(7, quadratic, linear: true, text: true))
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(try XCTUnwrap(runs.first), "BA")])
        let edited = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: edited).text(1).text, "BA")
        let original = try await pixels(edited)
        XCTAssertEqual(Int(rgb(original, 48, 30)[0]), 137, accuracy: 4)
        let erased = try PDFRedactedCopy(source: edited, pageCount: 1,
            regions: [1: [CGRect(x: 40, y: 25, width: 12, height: 15)]], style: .erase).data
        let reopened = try await pixels(erased)
        XCTAssertEqual(rgb(reopened, 48, 30), [255,255,255])
        XCTAssertEqual(Int(rgb(reopened, 64, 30)[0]), Int(rgb(original, 64, 30)[0]), accuracy: 4)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try edited.write(to: URL(fileURLWithPath: dir).appendingPathComponent("profile-mesh.pdf"))
            try erased.write(to: URL(fileURLWithPath: dir).appendingPathComponent("profile-mesh-erased.pdf"))
        }
        XCTAssertThrowsError(try program(sample(5, nil, linear: true, invalid: true)))
        XCTAssertThrowsError(try program(sample(5, "[\(channel)]")))
        XCTAssertThrowsError(try program(sample(5, channel)))
    }

    @MainActor func testPatchMeshShading() async throws {
        func patch(_ type: Int, reuse: Int = 1, bend: UInt8 = 0, text: Bool = false,
                   invalid: Bool = false, truncate: Bool = false) throws -> Data {
            // Rotate the perimeter so all three reuse flags select the same
            // right-hand edge. The two curved boundaries bow down six points.
            func rotated(_ values: [UInt8]) -> [UInt8] {
                let skip = ((5 - reuse) % 4) * (values.count / 4)
                return Array(values.dropFirst(skip)) + Array(values.prefix(skip))
            }
            var bytes: [UInt8] = [invalid ? 1 : 0]
            bytes += rotated([15,20, 25,12, 35,12, 45,20, 45,30, 45,40,
                              45,50, 35,42, 25,42, 15,50, 15,40, 15,30])
            if type == 7 { bytes += rotated([25+bend,22, 35+bend,22, 35+bend,32, 25+bend,32]) }
            bytes += rotated([255,0,0, 0,255,0, 0,255,0, 255,0,0])
            bytes += [UInt8(reuse), 55,50, 65,50, 75,50, 75,40, 75,30, 75,20, 65,20, 55,20]
            if type == 7 { bytes += [55,30, 55,40, 65,40, 65,30] }
            bytes += [0,0,255, 0,0,255]
            if truncate { bytes.removeLast() }
            let hex = bytes.map { String(format: "%02X", $0) }.joined() + ">"
            let font = text ? try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")) : Data()
            return fixture("/S sh" + (text ? " BT /F 10 Tf 18 55 Td (AB) Tj ET" : ""), annotation:
                "/Resources << /Shading << /S 10 0 R >> /Font << /F 6 0 R >> >>", font: font, extraObjects: [
                    """
                    << /ShadingType \(type) /BitsPerFlag 8 /BitsPerCoordinate 8 /BitsPerComponent 8
                    /ColorSpace /DeviceRGB /Decode [0 255 0 255 0 1 0 1 0 1]
                    /Length \(hex.utf8.count) /Filter /ASCIIHexDecode >>
                    stream
                    \(hex)
                    endstream
                    """
                ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func rgb(_ bytes: Data, _ x: Int, _ y: Int) -> [UInt8] {
            let i = ((70 - y) * 3 * 240 + (x - 8) * 3) * 4
            return [bytes[i + 2], bytes[i + 1], bytes[i]]
        }
        let coons = try patch(6)
        let expected = try await pixels(coons)
        XCTAssertEqual(rgb(expected, 30, 47), [255,255,255])
        XCTAssertEqual(rgb(expected, 30, 16)[2], 0)
        XCTAssertGreaterThan(rgb(expected, 45, 35)[1], 250)
        XCTAssertEqual(Int(rgb(expected, 60, 35)[2]), 128, accuracy: 2)
        for type in [6, 7] {
            for flag in 1...3 {
                let image = try await pixels(patch(type, reuse: flag))
                XCTAssertEqual(expected, image)
            }
            XCTAssertThrowsError(try program(patch(type, invalid: true)))
            XCTAssertThrowsError(try program(patch(type, truncate: true)))
        }
        let tensor = try patch(7, bend: 8, text: true)
        let editor = try PDFEditingDocument(data: tensor)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(try XCTUnwrap(runs.first), "BA")])
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        let bent = try await pixels(saved)
        XCTAssertGreaterThan(Int(rgb(bent, 30, 29)[0]) - Int(rgb(expected, 30, 29)[0]), 25)
        let clean = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 40, y: 30, width: 12, height: 10)]], style: .erase).data
        let reopened = try await pixels(clean)
        XCTAssertEqual(rgb(reopened, 45, 35), [255,255,255])
        XCTAssertEqual(Int(rgb(reopened, 60, 35)[2]), 128, accuracy: 4)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            for (name, data) in [("coons", coons), ("tensor", saved), ("erased", clean)] {
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("patch-\(name).pdf"))
            }
        }
    }

    @MainActor func testGouraudMeshShading() async throws {
        let lattice = "0000FF0000FF0000FF0000FF0000FFFFFFFFFFFF"
        let free = "0824127E"
        let reuseFirst = "240812BE"
        func mesh(_ hex: String, rotation: Int = 0, extra: String = "", content: String = "/S sh",
                  text: Bool = false, gray: Bool = false) throws -> Data {
            let grid = hex == lattice
            let spec = grid ? "/ShadingType 5 /VerticesPerRow 2 /BitsPerCoordinate 8 /BitsPerComponent 8"
                            : "/ShadingType 4 /BitsPerFlag 2 /BitsPerCoordinate 1 /BitsPerComponent 1"
            let color = gray ? "/DeviceGray /Decode [16 80 20 60 0 1]" :
                               "/DeviceRGB /Decode [16 80 20 60 0 1 0 1 0 1]"
            let font = text ? try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")) : Data()
            return fixture(content + (text ? " BT /F 10 Tf 18 60 Td (AB) Tj ET" : ""), rotation: rotation,
                annotation: "/Resources << /Shading << /S 10 0 R >> /Font << /F 6 0 R >> >>", font: font, extraObjects: [
                    """
                    << \(spec) /ColorSpace \(color) \(extra) /Length \(hex.utf8.count + 1) /Filter /ASCIIHexDecode >>
                    stream
                    \(hex)>
                    endstream
                    """
                ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for angle in [0, 90, 180, 270] {
            let command = "q 20 20 50 35 re W n 1 .1 -.1 1 4 -2 cm /S sh Q"
            let expected = try await pixels(mesh(lattice, rotation: angle, content: command))
            for variant in [free, reuseFirst] {
                let actual = try await pixels(mesh(variant, rotation: angle, content: command))
                XCTAssertEqual(actual, expected)
            }
        }
        func rgb(_ image: Data, _ x: Int, _ y: Int) -> [UInt8] {
            let i = ((70 - y) * 3 * 240 + (x - 8) * 3) * 4
            return [image[i + 2], image[i + 1], image[i]]
        }
        let original = try await pixels(mesh(free))
        for (x,y,expected) in [(32,30,[128,64,64]), (64,50,[128,191,191]), (48,40,[0,128,128])] {
            for (actual, target) in zip(rgb(original, x, y), expected) {
                XCTAssertEqual(Int(actual), target, accuracy: 3)
            }
        }
        let clipped = try await pixels(mesh(free, extra: "/BBox [24 28 56 44]"))
        XCTAssertEqual(rgb(clipped, 32, 30), rgb(original, 32, 30))
        XCTAssertEqual(rgb(clipped, 64, 50), [255,255,255])
        let gray = try await pixels(mesh("00281878", gray: true))
        XCTAssertEqual(rgb(gray, 48, 40), [255,255,255])
        XCTAssertLessThan(rgb(gray, 18, 22)[0], 30)
        let editor = try PDFEditingDocument(data: mesh(lattice, text: true))
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(try XCTUnwrap(runs.first), "BA")])
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        let edited = try await pixels(saved)
        XCTAssertEqual(rgb(edited, 32, 30), rgb(original, 32, 30))
        let clean = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 40, y: 30, width: 12, height: 20)]], style: .erase).data
        let reopened = try await pixels(clean)
        XCTAssertEqual(rgb(reopened, 48, 40), [255,255,255])
        XCTAssertLessThan(rgb(reopened, 32, 30)[1], 75)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            for (name, data) in [("free", try mesh(free)), ("edited", saved), ("erased", clean)] {
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mesh-\(name).pdf"))
            }
        }
        for invalid in ["0824", "08241200", "4824127E", "082412FE"] {
            XCTAssertThrowsError(try program(mesh(invalid)))
        }
    }

    func testSampleSplineAxes() {
        func value(_ t: Double, _ samples: [Double]) -> Double {
            PDFSampleAxis(t, count: samples.count, cubic: true).interpolate { samples[$0] }
        }
        XCTAssertEqual(value(0, [0.4]), 0.4)
        XCTAssertEqual(value(0.25, [0, 1]), 0.25)
        XCTAssertEqual(value(1.25, [0, 1, 0]), 0.75)
        let step: [Double] = [0, 0, 1, 1]
        XCTAssertEqual(value(1.25, step), 0.203125)
        XCTAssertEqual(value(1.75, step), 0.796875)
        XCTAssertEqual(value(0.5, step), -0.0625)
        XCTAssertEqual(value(2.5, step), 1.0625)
        XCTAssertEqual(value(3, step), 1)
        XCTAssertEqual(value(0.5, [0, 1, 1, 0]), 0.5)
    }

    @MainActor func testFunctionBasedShading() async throws {
        let rgb = "0 1 0 1 0 1"
        func stream(_ attributes: String, _ body: String) -> String {
            "<< \(attributes) /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        }
        func calc(_ code: String, range: String = "0 1") -> String {
            stream("/FunctionType 4 /Domain [0 1 0 1] /Range [\(range)]", "{ \(code) }")
        }
        // (x, y, x*y) at the four corners, x changing fastest, no row padding.
        let grid = "/FunctionType 0 /Domain [0 1 0 1] /Range [0 1 0 1 0 1] /Size [2 2] /BitsPerSample 1 /Filter /ASCIIHexDecode"
        let sampled = stream(grid, "1170>")
        func sample(_ functions: [String], transform: String = "64 0 0 40 16 20", extra: String = "",
                    color: String = "DeviceRGB", text: Bool = false) throws -> Data {
            let font = text ? try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")) : Data()
            let refs = functions.count == 1 ? "11 0 R" : "[11 0 R 12 0 R 13 0 R]"
            return fixture("/S sh" + (text ? " BT /F 10 Tf 18 60 Td (AB) Tj ET" : ""),
                annotation: "/Resources << /Shading << /S 10 0 R >> /Font << /F 6 0 R >> >>", font: font,
                extraObjects: ["<< /ShadingType 1 /ColorSpace /\(color) /Matrix [\(transform)] /Function \(refs) \(extra) >>"] + functions)
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func color(_ bytes: Data, _ x: Int, _ y: Int) -> [UInt8] {
            let i = ((70 - y) * 240 + x - 8) * 12
            return [bytes[i + 2], bytes[i + 1], bytes[i]]
        }
        let source = try sample([sampled])
        let image = try await pixels(source)
        XCTAssertEqual(color(image, 12, 40), [255,255,255])
        XCTAssertEqual(color(image, 32, 50), [64,190,48])
        let formula = calc("2 copy mul", range: rgb)
        for functions in [[formula], [calc("pop"), calc("exch pop"), calc("mul")]] {
            let actual = try await pixels(sample(functions))
            XCTAssertEqual(actual, image)
        }
        let short = try await pixels(sample([stream(grid + " /Order 3", "1170>")]))
        XCTAssertEqual(short, image)
        // The middle segment of [0,0,1,1] is t*(.5+t*(1.5-t)).
        // The grid is the outer product of two such steps, packed MSB first.
        let axis = "dup dup 1.5 exch sub mul .5 add mul"
        let grayGrid = "/FunctionType 0 /Domain [0 1 0 1] /Range [0 1] /BitsPerSample 1 /Filter /ASCIIHexDecode /Order 3"
        for (shape, bits, formula) in [("/Size [4 4] /Encode [1 2 1 2]", "0033>", "\(axis) exch \(axis) mul"),
                                       ("/Size [4 2] /Encode [1 2 0 1]", "03>", "exch \(axis) mul")] {
            let surface = try sample([stream(grayGrid + " " + shape, bits)], color: "DeviceGray")
            let actual = try await pixels(surface)
            let reference = try await pixels(sample([calc(formula)], color: "DeviceGray"))
            XCTAssertEqual(actual, reference, shape)
        }
        let swapped = try await pixels(sample([sampled], transform: "0 40 64 0 16 20", extra: "/BBox [24 20 72 60]"))
        XCTAssertEqual(color(swapped, 32, 50), [190,64,48])
        XCTAssertEqual(color(swapped, 20, 40), [255,255,255])
        let reverse = stream(grid + " /Encode [1 0 1 0] /Decode [0 1 0 1 1 0]", "1170>")
        let reversed = try await pixels(sample([reverse]))
        XCTAssertEqual(color(reversed, 32, 50), [191,65,207])
        let gray = try await pixels(sample([calc("pop", range: ".25 .75")], extra: "/Domain [-1 2 0 1]", color: "DeviceGray"))
        XCTAssertEqual(color(gray, 10, 40), [64,64,64])
        XCTAssertEqual(color(gray, 85, 40), [191,191,191])
        let editor = try PDFEditingDocument(data: sample([formula], text: true))
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(try XCTUnwrap(runs.first), "BA")])
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        let erased = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 42, y: 34, width: 12, height: 12)]], style: .erase).data
        let opened = try await pixels(erased)
        XCTAssertEqual(color(opened, 48, 40), [255,255,255])
        XCTAssertEqual(Int(color(opened, 32, 50)[2]), 48, accuracy: 2)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            for (key, data) in [("sampled", source), ("edited", saved), ("erased", erased)] {
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("surface-\(key).pdf"))
            }
        }
        for bad in [stream(grid, "11>"), stream(grid + " /Order 2", "1170>"),
                    stream(grid.replacingOccurrences(of: "[2 2]", with: "[0 1]"), "1170>"),
                    calc("mul", range: rgb), calc("2 copy mul", range: "1 0 0 1 0 1")] {
            XCTAssertThrowsError(try program(sample([bad])))
        }
        XCTAssertThrowsError(try program(sample([sampled], transform: "1 2 2 4 0 0")))
    }

    @MainActor func testNonNestedRadialShading() async throws {
        let sweep = "28 40 10 68 40 10"
        func sample(_ coords: String, extend: String = "false false", extra: String = "",
                    command: String = "/S sh", text: Bool = false) throws -> Data {
            let font = text ? try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")) : Data()
            return fixture(command + (text ? " BT /F 10 Tf 18 60 Td (AB) Tj ET" : ""),
                annotation: "/Resources << /Shading << /S 10 0 R >> /Font << /F 6 0 R >> /ExtGState << /A << /ca .5 >> >> >>",
                font: font, extraObjects: ["""
                    << /ShadingType 3 /Coords [\(coords)] /Extend [\(extend)] \(extra)
                    /ColorSpace /DeviceRGB /Function << /FunctionType 2 /Domain [0 1] /N 1 /C0 [1 0 0] /C1 [0 0 1] >> >>
                    """])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func rgb(_ bytes: Data, _ x: Int, _ y: Int = 40) -> [UInt8] {
            let i = ((70 - y) * 240 + x - 8) * 12
            return [bytes[i + 2], bytes[i + 1], bytes[i]]
        }
        let white: [UInt8] = [255,255,255]
        let data = try sample(sweep)
        let plain = try await pixels(data)
        // At x=48 both t=.25 and .75 are in range. At x=68 the
        // second intersection lies beyond 1, so the earlier one wins.
        for x in [48, 68] {
            XCTAssertEqual(Int(rgb(plain, x)[2]), 192, accuracy: 2)
            XCTAssertEqual(rgb(plain, x)[1], 0)
        }
        XCTAssertEqual(rgb(plain, 12), white)
        XCTAssertEqual(rgb(plain, 84), white)
        XCTAssertEqual(rgb(plain, 48, 54), white)
        let leading = try await pixels(sample(sweep, extend: "true false"))
        XCTAssertEqual(rgb(leading, 12), [255,0,0])
        XCTAssertEqual(rgb(leading, 84), white)
        let trailing = try await pixels(sample(sweep, extend: "false true"))
        XCTAssertEqual(rgb(trailing, 12), white)
        XCTAssertEqual(rgb(trailing, 68), [0,0,255])
        XCTAssertEqual(rgb(trailing, 84), [0,0,255])
        let shrinking = try await pixels(sample("28 40 15 68 40 5"))
        XCTAssertEqual(Int(rgb(shrinking, 48)[2]), 179, accuracy: 2)
        let tangent = try await pixels(sample("28 40 0 48 40 20", extend: "true true"))
        XCTAssertEqual(Int(rgb(tangent, 48)[2]), 129, accuracy: 2)
        XCTAssertEqual(rgb(tangent, 16), white)
        let clipped = try await pixels(sample(sweep, extra: "/BBox [30 20 55 60]",
            command: "q 1 0 0 1 5 0 cm /A gs /S sh Q"))
        XCTAssertEqual(rgb(clipped, 33), white)
        XCTAssertEqual(rgb(clipped, 61), white)
        XCTAssertEqual(Int(rgb(clipped, 53)[1]), 128, accuracy: 1)
        let editor = try PDFEditingDocument(data: sample(sweep, text: true))
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(try XCTUnwrap(runs.first), "BA")])
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        let edited = try await pixels(saved)
        XCTAssertEqual(rgb(edited, 48), rgb(plain, 48))
        let erased = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 42, y: 34, width: 12, height: 12)]], style: .erase).data
        let reopened = try await pixels(erased)
        XCTAssertEqual(rgb(reopened, 48), white)
        XCTAssertEqual(Int(rgb(reopened, 68)[2]), 192, accuracy: 3)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            for (label, bytes) in [("source", data), ("edited", saved), ("erased", erased)] {
                try bytes.write(to: URL(fileURLWithPath: dir).appendingPathComponent("radial-sweep-\(label).pdf"))
            }
        }
    }

    @MainActor func testCustomShadingDomainsAndNestedEncode() async throws {
        func sample(_ fn: String, _ domain: String, radial: Bool = false, text: Bool = false) throws -> Data {
            let spec = radial ? "/ShadingType 3 /Coords [48 40 0 48 40 24]" : "/ShadingType 2 /Coords [16 40 80 40]"
            let font = text ? try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")) : Data()
            return fixture("/S sh" + (text ? " BT /F 10 Tf 18 35 Td (AB) Tj ET" : ""), annotation:
                "/Resources << /Shading << /S 10 0 R >> /Font << /F 6 0 R >> >>", font: font,
                extraObjects: ["<< \(spec) /ColorSpace /DeviceRGB /Domain [\(domain)] /Function \(fn) /Extend [true true] >>"])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func line(_ a: String, _ b: String) -> String {
            "<< /FunctionType 2 /Domain [0 1] /C0 [\(a)] /C1 [\(b)] /N 1 >>"
        }
        let clipped = "<< /FunctionType 2 /Domain [0 2] /C0 [0 0 1] /C1 [.5 0 .5] /Range [.25 .75 0 1 .25 .75] /N 1 >>"
        let low = ".25 0 .75", high = ".75 0 .25"
        let plateaus = """
            << /FunctionType 3 /Domain [0 1] /Bounds [.375 .625] /Encode [0 1 0 1 0 1]
            /Functions [\(line(low, low)) \(line(low, high)) \(line(high, high))] >>
            """
        let red = "1 0 0", blue = "0 0 1", mid = ".5 0 .5"
        let inner = """
            << /FunctionType 3 /Domain [2 6] /Bounds [4] /Encode [0 1 1 0]
            /Functions [\(line(red, blue)) \(line(red, blue))] >>
            """
        let nested = "<< /FunctionType 3 /Domain [-2 2] /Bounds [] /Encode [5 3] /Functions [\(inner)] >>"
        let triangle = """
            << /FunctionType 3 /Domain [0 1] /Bounds [.5] /Encode [0 1 1 0]
            /Functions [\(line(mid, blue)) \(line(mid, blue))] >>
            """
        let power = "<< /FunctionType 2 /Domain [0 2] /C0 [0 0 1] /C1 [.25 0 .75] /N 2 >>"
        let reverse = "<< /FunctionType 3 /Domain [0 1] /Bounds [] /Encode [.75 .25] /Functions [\(line(blue, red))] >>"
        let fixed = "<< /FunctionType 3 /Domain [0 1] /Bounds [] /Encode [.5 .5] /Functions [\(line(blue, red))] >>"
        let disjoint = """
            << /FunctionType 3 /Domain [0 1] /Bounds [] /Encode [0 1] /Range [.875 1 0 1 0 .125]
            /Functions [\(clipped)] >>
            """
        for radial in [false, true] {
            for (fn, domain, reference) in [(clipped, "-1 3", plateaus), (nested, "-2 2", triangle),
                (reverse, "0 1", line(high, low)), (fixed, "0 1", line(mid, mid)),
                (disjoint, "0 1", line(".875 0 .125", ".875 0 .125")),
                (power, "0 2", line(blue, red).replacingOccurrences(of: "/N 1", with: "/N 2"))] {
                let actual = try await pixels(sample(fn, domain, radial: radial))
                let expected = try await pixels(sample(reference, "0 1", radial: radial))
                XCTAssertEqual(actual, expected, domain)
            }
        }
        let editor = try PDFEditingDocument(data: sample(nested, "-2 2", text: true))
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(try XCTUnwrap(runs.first), "BA")])
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        // The mask is in PDF user space. This fixture's CropBox starts at (8, 10).
        func eraseLeft(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 8, y: 10, width: 40, height: 60)]], style: .erase).data
        }
        let erased = try eraseLeft(saved)
        XCTAssertTrue(try program(erased).resources.images.isEmpty)
        let reopened = try await pixels(erased)
        let reference = try await pixels(eraseLeft(sample(triangle, "0 1")))
        XCTAssertEqual(reopened, reference)
        XCTAssertEqual(Array(reopened[0..<3]), [255,255,255])
        let offset = (90 * 240 + 180) * 4
        XCTAssertEqual(reopened[offset + 1], 0)
        XCTAssertGreaterThan(reopened[offset], reopened[offset + 2])
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try erased.write(to: URL(fileURLWithPath: dir).appendingPathComponent("shading-domains.pdf"))
        }
        for bad in [clipped.replacingOccurrences(of: ".25 .75", with: ".75 .25"),
                    inner.replacingOccurrences(of: "[4]", with: "[6]"),
                    power.replacingOccurrences(of: "[0 2]", with: "[2 2]"),
                    nested.replacingOccurrences(of: "[5 3]", with: "[5]")] {
            XCTAssertThrowsError(try program(sample(bad, "0 1")))
        }
    }

    @MainActor func testShadingFunctionArrays() async throws {
        func exponential(_ a: String, _ b: String) -> String {
            "<< /FunctionType 2 /Domain [0 1] /C0 [\(a)] /C1 [\(b)] /N 1 >>"
        }
        func step(_ split: String, _ a: String, _ b: String) -> String {
            "<< /FunctionType 3 /Domain [0 1] /Bounds [\(split)] /Encode [0 1 0 1] " +
            "/Functions [\(exponential(a, a)) \(exponential(b, b))] >>"
        }
        func calculator(_ body: String, _ range: String) -> String {
            "<< /FunctionType 4 /Domain [0 1] /Range [\(range)] /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        }
        func sample(_ function: String, radial: Bool = false, text: Bool = false) throws -> Data {
            let spec = radial ? "/ShadingType 3 /Coords [48 40 24 44 38 0]" : "/ShadingType 2 /Coords [16 40 80 40]"
            let font = text ? try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")) : Data()
            return fixture("/S sh" + (text ? " BT /F 10 Tf 18 35 Td (AB) Tj ET" : ""), annotation:
                "/Resources << /Shading << /S 10 0 R >> /Font << /F 6 0 R >> >>", font: font, extraObjects: [
                    "<< \(spec) /ColorSpace /DeviceRGB /Function \(function) /Extend [true true] >>",
                    "<< /FunctionType 0 /Size [2] /BitsPerSample 4 /Domain [0 1] /Range [0 1] " +
                    "/Length 3 /Filter /ASCIIHexDecode >>\nstream\nF0>\nendstream",
                    calculator("{ dup mul }", "0 1"),
                    calculator("{ dup 1 exch sub exch dup dup mul exch }", "0 1 0 1 0 1")
                ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let mixed = "[11 0 R 12 0 R \(exponential("0", "1"))]"
        let sharp = "[\(step(".375", "1", "0")) \(step(".375", "0", "1")) \(exponential("0", "0"))]"
        let separate = "[\(step(".25", "1", "0")) \(step(".75", "0", "1")) \(exponential("0", "0"))]"
        for radial in [false, true] {
            for (source, reference) in [(mixed, "13 0 R"), (sharp, step(".375", "1 0 0", "0 1 0"))] {
                let a = try await pixels(sample(source, radial: radial))
                let b = try await pixels(sample(reference, radial: radial))
                XCTAssertEqual(a, b)
            }
        }
        let data = try sample(separate)
        let image = try await pixels(data)
        func rgb(_ x: Int) -> [UInt8] {
            let i = (90 * 240 + (x - 8) * 3) * 4
            return [image[i + 2], image[i + 1], image[i]]
        }
        XCTAssertEqual(rgb(25), [255,0,0])
        XCTAssertEqual(rgb(48), [0,0,0])
        XCTAssertEqual(rgb(72), [0,255,0])
        let editor = try PDFEditingDocument(data: sample(mixed, text: true))
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(try XCTUnwrap(runs.first), "BA")])
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        _ = try await pixels(saved)
        let clean = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 40, y: 30, width: 12, height: 20)]], style: .erase).data
        let reopened = try await pixels(clean)
        let center = (90 * 240 + 120) * 4
        XCTAssertEqual(Array(reopened[center..<(center + 3)]), [255,255,255])
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("channel-edited.pdf"))
            try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("channel-erased.pdf"))
        }
        for invalid in ["[11 0 R 12 0 R]", "[11 0 R null 12 0 R]", "[11 0 R 12 0 R 13 0 R]"] {
            XCTAssertThrowsError(try program(sample(invalid)))
        }
    }

    func testCalculatorStackAndLimits() throws {
        func run(_ body: String, _ n: Int = 1, budget: Int = 4096) throws -> [Double] {
            var remaining = budget
            return try PDFCalculator(Data(("{ " + body + " }").utf8)).evaluate(0.25, outputs: n, budget: &remaining)
        }
        XCTAssertEqual(try run("dup .5 lt { 2 mul } { 0 div } ifelse"), [0.5])
        XCTAssertEqual(try run("true false xor { 4 mul } if"), [1])
        XCTAssertEqual(try run("pop 1 2 3 3 -1 roll 2 copy 4 index", 6), [2,3,1,3,1,2])
        XCTAssertEqual(try run("pop 7 2 idiv 8 3 mod add 1 bitshift"), [10])
        XCTAssertEqual(try run("pop -1 -1 bitshift 255 and"), [255])
        XCTAssertEqual(try run("pop 1 0 atan sin"), [1])
        XCTAssertEqual(try run("pop -1.5 round"), [-1])
        XCTAssertEqual(try run("pop 2 3 exp 2 div sqrt"), [2])
        XCTAssertEqual(try run("dup % multiply\n mul"), [0.0625])
        for bad in ["false { file } if", "true { pop }", "pop pop", "0 div", "neg sqrt", "dup",
                    "true add", "pop 1 0 mod", "pop -2147483648 -1 idiv", "1 index",
                    "pop false", "1 2 5 roll", "1e5 mul", String(repeating: "dup ", count: 100)] {
            XCTAssertThrowsError(try run(bad), bad)
        }
        XCTAssertThrowsError(try run("dup mul", budget: 1))
        XCTAssertThrowsError(try PDFCalculator(Data("{} {}".utf8)))
        XCTAssertThrowsError(try PDFCalculator(Data(String(repeating: "{", count: 33).utf8)))
    }

    @MainActor func testCalculatorShadingAndRedaction() async throws {
        func sample(_ radial: Bool, _ body: String?, domain: String = "0 1", range: String = "0 1 0 1 0 1") -> Data {
            let spec = radial ? "/ShadingType 3 /Coords [45 40 0 48 40 28]" : "/ShadingType 2 /Coords [16 40 80 40]"
            let function = body.map {
                "<< /FunctionType 4 /Domain [0 1] /Range [\(range)] /Length \($0.utf8.count) >>\nstream\n\($0)\nendstream"
            } ?? "<< /FunctionType 2 /Domain [0 1] /N 2 /C0 [1 0 0] /C1 [0 0 1] >>"
            return fixture("/S sh", annotation: "/Resources << /Shading << /S 10 0 R >> >>", extraObjects: [
                "<< \(spec) /Domain [\(domain)] /ColorSpace /DeviceRGB /Function 11 0 R /Extend [true true] >>",
                function
            ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func erase(_ source: Data) throws -> Data {
            try PDFRedactedCopy(source: source, pageCount: 1,
                                regions: [1: [CGRect(x: 41, y: 35, width: 8, height: 10)]], style: .erase).data
        }
        for radial in [false, true] {
            let source = sample(radial, "{ dup mul dup 1 exch sub 0 3 -1 roll }")
            let reference = sample(radial, nil)
            let expected = try await pixels(reference)
            let actual = try await pixels(source)
            XCTAssertEqual(actual, expected)
            let saved = try erase(source)
            let reopened = try await pixels(saved)
            let control = try await pixels(erase(reference))
            XCTAssertEqual(reopened, control)
            XCTAssertNotEqual(reopened, actual)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let name = radial ? "calculator-radial.pdf" : "calculator-axial.pdf"
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
        let split = sample(false, "{ .375 lt { 2 0 0 } { 0 0 1 } ifelse }",
                           domain: "-1 2", range: "0 .5 0 1 0 1")
        let image = try await pixels(split)
        func rgb(_ x: Int) -> [UInt8] {
            let i = (90 * 240 + (x - 8) * 3) * 4
            return [image[i+2], image[i+1], image[i]]
        }
        XCTAssertEqual(Int(rgb(45)[0]), 128, accuracy: 1)
        XCTAssertEqual(rgb(46), [0,0,255])
        XCTAssertThrowsError(try program(sample(false, "{ dup .5 lt { dup dup } { exit } ifelse }")))
        XCTAssertThrowsError(try program(sample(false, "{ dup }")))
        XCTAssertThrowsError(try program(sample(false, "{ dup dup }", range: "0 1 1 0 0 1")))
    }

    @MainActor func testPackedSampledShading() async throws {
        func sample(_ radial: Bool, _ bits: Int, _ colors: String, _ parameters: String = "",
                    domain: String = "0 1", input: String = "0 1", truncate: Bool = false) -> Data {
            let spec = radial ? "/ShadingType 3 /Coords [45 40 0 48 40 28]" : "/ShadingType 2 /Coords [16 40 80 40]"
            var packed = [UInt8](repeating: 0, count: (colors.count * bits + 7) / 8)
            for (i, value) in colors.enumerated() where value == "1" {
                for bit in (i * bits)..<((i + 1) * bits) {
                    packed[bit / 8] |= 128 >> (bit % 8)
                }
            }
            if truncate { packed.removeLast() }
            let bytes = packed.map { String(format: "%02X", $0) }.joined() + ">"
            return fixture("/S sh", annotation: "/Resources << /Shading << /S 10 0 R >> >>", extraObjects: [
                "<< \(spec) /Domain [\(domain)] /ColorSpace /DeviceRGB /Function 11 0 R /Extend [true true] >>",
                """
                << /FunctionType 0 /Size [\(colors.count / 3)] /Domain [\(input)] /Range [0 1 0 1 0 1]
                /BitsPerSample \(bits) \(parameters) /Filter /ASCIIHexDecode /Length \(bytes.utf8.count) >>
                stream
                \(bytes)
                endstream
                """
            ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func erased(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                                regions: [1: [CGRect(x: 41, y: 35, width: 8, height: 10)]], style: .erase).data
        }
        for radial in [false, true] {
            let reference = sample(radial, 8, "100010001")
            let expected = try await pixels(reference)
            for bits in [1, 2, 4, 8, 12, 16, 24, 32] {
                let data = sample(radial, bits, "001010100", "/Encode [2 0]", domain: "2 6", input: "2 6")
                let actual = try await pixels(data)
                XCTAssertEqual(actual, expected, "bits \(bits), radial \(radial)")
            }
            let spline = sample(radial, 12, "000000111111", "/Order 3 /Encode [1 2]")
            let forward = try await pixels(spline)
            let reverse = try await pixels(sample(radial, 1, "111111000000", "/Order 3 /Encode [2 1]"))
            XCTAssertEqual(forward, reverse)
            let linear = try await pixels(sample(radial, 8, "000111"))
            XCTAssertNotEqual(forward, linear)
            if !radial {
                let index = (90 * 240 + (32 - 8) * 3) * 4
                let x = (16 * 3.0 + 0.5) / 192
                XCTAssertEqual(Double(forward[index]), x * (0.5 + x * (1.5 - x)) * 255, accuracy: 1)
            }
            let exported = try erased(spline)
            let reopenedSpline = try await pixels(exported)
            XCTAssertNotEqual(reopenedSpline, forward)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let name = radial ? "spline-radial.pdf" : "spline-axial.pdf"
                try exported.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
            // A decoded ramp from -0.5 to 1.5 saturates at 1/4 and 3/4.
            let clipped = sample(radial, 12, "000111", "/Decode [-.5 1.5 -.5 1.5 -.5 1.5]")
            let limited = sample(radial, 4, "000111", domain: "0 4", input: "1 3")
            let scaled = sample(radial, 16, "000111", "/Encode [-.5 1.5]")
            let ramp = try await pixels(clipped)
            XCTAssertNotEqual(ramp, expected)
            for data in [limited, scaled] {
                let rendered = try await pixels(data)
                XCTAssertEqual(rendered, ramp)
            }
            let saved = try erased(clipped)
            let reopened = try await pixels(saved)
            let comparison = try await pixels(erased(limited))
            XCTAssertEqual(reopened, comparison)
            XCTAssertNotEqual(reopened, ramp)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let name = radial ? "sampled-radial.pdf" : "sampled-axial.pdf"
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
        XCTAssertThrowsError(try program(sample(false, 12, "001010100", truncate: true)))
        XCTAssertThrowsError(try program(sample(false, 3, "100001")))
        XCTAssertThrowsError(try program(sample(false, 8, "000000111111", "/Order 2")))
        XCTAssertThrowsError(try program(sample(false, 2, "100001", "/Encode [1]")))
        XCTAssertThrowsError(try program(sample(false, 4, "100001", input: "1 1")))
    }

    @MainActor func testShadingDropsInvisibleSamples() async throws {
        func source(radial: Bool, hidden: String, angle: Int) -> Data {
            let spec = radial ? "/ShadingType 3 /Coords [45 40 0 48 40 28]"
                              : "/ShadingType 2 /Coords [16 40 80 40]"
            var colors = ["ff0000", "e00020", "c00040", "a00060", "800080", "6000a0", "4000c0", "2000e0", "0000ff"]
            colors[radial ? 0 : 4] = hidden
            let bytes = colors.joined() + ">"
            return fixture("/S sh", rotation: angle, annotation: "/Resources << /Shading << /S 10 0 R >> >>",
                           extraObjects: [
                "<< \(spec) /ColorSpace /DeviceRGB /Function 11 0 R /Extend [true true] >>",
                """
                << /FunctionType 0 /Size [9] /Domain [0 1] /Range [0 1 0 1 0 1]
                /BitsPerSample 8 /Filter /ASCIIHexDecode /Length \(bytes.utf8.count) >>
                stream
                \(bytes)
                endstream
                """
            ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for radial in [false, true] {
            let mask = radial ? CGRect(x: 36, y: 31, width: 18, height: 18)
                              : CGRect(x: 36, y: 10, width: 24, height: 60)
            for angle in [0, 90, 180, 270] {
                var results = [Data]()
                for hidden in ["00ff00", "ffff00"] {
                    let original = source(radial: radial, hidden: hidden, angle: angle)
                    let copy = try PDFRedactedCopy(source: original, pageCount: 1, regions: [1: [mask]], style: .erase)
                    let scene = try program(copy.data)
                    XCTAssertTrue(scene.resources.images.isEmpty)
                    let image = try await pixels(copy.data)
                    results.append(image)
                    let before = try await pixels(original)
                    XCTAssertNotEqual(before, image)
                    let geometry = try program(original).geometry
                    let scale = 240 / geometry.size.width
                    let cut = mask.applying(geometry.userToPage).applying(CGAffineTransform(scaleX: scale, y: scale))
                    var maxError = 0, clear = true
                    for i in stride(from: 0, to: image.count, by: 4) {
                        let point = CGPoint(x: i / 4 % 240, y: i / 4 / 240)
                        if cut.insetBy(dx: 2, dy: 2).contains(point) {
                            if image[i] != 255 || image[i + 1] != 255 || image[i + 2] != 255 { clear = false }
                        } else if !cut.insetBy(dx: -2, dy: -2).contains(point) {
                            for channel in i...i+2 { maxError = max(maxError, abs(Int(before[channel]) - Int(image[channel]))) }
                        }
                    }
                    XCTAssertTrue(clear)
                    XCTAssertLessThanOrEqual(maxError, 3, "radial \(radial) angle \(angle)")
                    if angle == 0, let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                        let name = "ramp-\(radial ? "radial" : "linear")-\(hidden).pdf"
                        try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
                    }
                }
                XCTAssertEqual(results[0], results[1])
            }
        }
    }

    func testEmptyBorderlessLinkAndGrayStencil() throws {
        func sample(_ color: String, width: Int) throws -> Data {
            let fields = "/Resources << /XObject << /Dot 10 0 R >> >> " +
                "/Annots [<< /Subtype /Link /Rect [54 30 54 15] /Border [0 0 0] /BS << /W \(width) >> >>]"
            return fixture("1 0 0 rg 20 0 0 20 20 20 cm /Dot Do", annotation: fields, extraObjects: [
                """
                << /Type /XObject /Subtype /Image /ImageMask true /Width 2 /Height 1
                   /BitsPerComponent 1 /ColorSpace /\(color) /Filter /ASCIIHexDecode /Length 3 >>
                stream
                40>
                endstream
                """
            ])
        }
        let page = try program(sample("DeviceGray", width: 0))
        XCTAssertFalse(page.commands.isEmpty)
        XCTAssertThrowsError(try program(sample("DeviceRGB", width: 0)))
        XCTAssertThrowsError(try program(sample("DeviceGray", width: 1)))
    }

    @MainActor func testShadingReplayEditAndReopen() async throws {
        let redBlue = "<< /FunctionType 2 /Domain [0 1] /N 1 /C0 [1 0 0] /C1 [0 0 1] >>"
        let stitched = """
            << /FunctionType 3 /Domain [0 1] /Bounds [.3] /Encode [0 1 1 0]
            /Functions [\(redBlue) \(redBlue)] >>
            """
        let samples = """
            << /FunctionType 0 /Domain [0 1] /Range [0 1 0 1 0 1] /Size [3] /BitsPerSample 8
            /Length 19 /Filter /ASCIIHexDecode >>
            stream
            FF000000FF000000FF>
            endstream
            """
        let resources = "/Resources << /Shading << /S 10 0 R >> /Font << /F 6 0 R >> >>"
        func sample(_ spec: String, angle: Int = 0, text: Bool = false, clip: String = "") throws -> Data {
            let body = "q 15 15 65 50 re W n 1 .1 0 .8 0 4 cm \(clip) /S sh Q"
            let font = text ? try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")) : Data()
            return fixture(body + (text ? " BT /F 10 Tf 18 35 Td (AB) Tj ET" : ""), rotation: angle,
                annotation: resources, font: font, extraObjects: ["<< /ColorSpace /DeviceRGB \(spec) >>", samples])
        }
        let linear = "/ShadingType 2 /Coords [20 20 70 60] /Function \(redBlue)"
        let radial = "/ShadingType 3 /Coords [48 40 5 48 40 25] /Function \(stitched)"
        let cases = [linear, radial,
            "/ShadingType 2 /Coords [25 20 58 20] /Extend [true false] /Function 11 0 R",
            "/ShadingType 3 /Coords [48 40 24 44 38 0] /Extend [true true] /Function \(redBlue)",
            linear.replacingOccurrences(of: "/N 1", with: "/N 2"),
            radial.replacingOccurrences(of: "\(redBlue) \(redBlue)", with: "11 0 R 11 0 R")]
        for (index, spec) in cases.enumerated() {
            for angle in [0, 90, 180, 270] {
                let data = try sample(spec, angle: angle)
                let size = try program(data).geometry.size
                let renderer = try PDFMetalDocument(data: data)
                let metal = try await renderer.pageImage(page: 1, width: size.width * 3)
                let quartz = try referencePage(data, 1, width: size.width * 3, size: size, annotations: .screen)
                let a = try XCTUnwrap(metal.dataProvider?.data) as Data
                let b = try XCTUnwrap(quartz.dataProvider?.data) as Data
                XCTAssertEqual(a.count, b.count)
                var error = 0, ink = 0
                for i in a.indices {
                    error += abs(Int(a[i]) - Int(b[i]))
                    if a[i] < 128 { ink += 1 }
                }
                print("PDF shading", index, angle, "mean error", Double(error) / Double(a.count))
                XCTAssertGreaterThan(ink, 1000)
                XCTAssertLessThan(Double(error) / Double(a.count), 2, "case \(index), rotation \(angle)")
            }
        }
        // Quartz paints outside the optional shading BBox on this sample.
        // Compare the transformed BBox with an equivalent explicit PDF clip.
        let bounded = try sample(cases[2] + " /BBox [12 15 68 50]")
        let explicit = try sample(cases[2], clip: "12 15 56 35 re W n")
        let clipped = try await PDFMetalDocument(data: bounded).pageImage(page: 1, width: 240)
        let expected = try await PDFMetalDocument(data: explicit).pageImage(page: 1, width: 240)
        let a = try XCTUnwrap(clipped.dataProvider?.data) as Data
        let b = try XCTUnwrap(expected.dataProvider?.data) as Data
        XCTAssertEqual(a[(70 - 53) * 3 * clipped.bytesPerRow + (34 - 8) * 12], 255)
        XCTAssertLessThan(a[(70 - 35) * 3 * clipped.bytesPerRow + (34 - 8) * 12], 5)
        XCTAssertLessThan(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }, a.count)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try bounded.write(to: URL(fileURLWithPath: dir).appendingPathComponent("shading-bbox.pdf"))
        }
        let mark = CGRect(x: 38, y: 28, width: 15, height: 15)
        for (index, spec) in [linear, cases[3], radial, cases[4]].enumerated() {
            let source = try sample(spec, text: true)
            let copy = try PDFRedactedCopy(source: source, pageCount: 1, regions: [1: [mark]], style: .blackout)
            let clean = try program(copy.data)
            XCTAssertTrue(clean.glyphs.isEmpty)
            XCTAssertTrue(clean.resources.images.isEmpty)
            let image = try await PDFMetalDocument(data: copy.data).pageImage(page: 1, width: 240)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            func rgb(_ x: Int, _ y: Int) -> [UInt8] {
                let start = (70 - y) * 3 * image.bytesPerRow + (x - 8) * 12
                return Array(bytes[start..<(start + 3)])
            }
            XCTAssertEqual(rgb(45, 35), [0, 0, 0])
            XCTAssertLessThan(rgb(60, 35)[1], 5)
            XCTAssertGreaterThan(rgb(60, 35).max() ?? 0, 100)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("shading-redacted-\(index).pdf"))
            }
        }
        let editor = try PDFEditingDocument(data: sample(radial, text: true))
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(try XCTUnwrap(runs.first), "BA")])
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 240)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("shading-edited.pdf"))
        }
        for bad in [linear + " /Extend [true]", linear + " /Domain [1 0]",
                    radial.replacingOccurrences(of: "40 25", with: "40 -1"),
                    linear.replacingOccurrences(of: "/N 1", with: "/N 0")] {
            XCTAssertThrowsError(try program(sample(bad)))
        }
    }

    @MainActor func testSoftMaskGeometryAndOpacity() async throws {
        func image(_ data: Data) async throws -> Data {
            let bitmap = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(bitmap.dataProvider?.data) as Data
        }
        for angle in [0, 90, 180, 270] {
            let content = "q /Mask gs 1 0 0 1 10 0 cm 0 g 8 25 40 20 re f /Clear gs 48 25 5 20 re f Q 68 25 5 20 re f"
            let actual = try await image(softMaskPage(content, rotation: angle))
            let reference = try await image(fixture("0 g 18 25 20 20 re f 58 25 5 20 re f 68 25 5 20 re f", rotation: angle))
            XCTAssertEqual(actual, reference, "rotation \(angle)")
        }
        let red = softMaskPage("/Mask gs /Layer Do", mode: "Luminosity", mask: "1 0 0 rg 18 25 20 20 re f")
        let tile = try await PDFMetalDocument(data: red).render(page: 1, pixels: CGSize(width: 80, height: 60))
        var bytes = [UInt8](repeating: 0, count: 4)
        tile.texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(20, 35, 1, 1), mipmapLevel: 0)
        XCTAssertEqual(Double(bytes[0]), 255 * 0.7, accuracy: 0.5)
        let expected = try await image(fixture("/A gs 0 g 18 25 20 20 re f"))
        for (mode, mask) in [("Alpha", "/Half gs 0 g"), ("Luminosity", ".5 g")] {
            let data = softMaskPage("/Mask gs /Layer Do", mode: mode, options: "/TR /Identity /BC [0]",
                                    mask: mask + " 18 25 20 20 re f")
            let result = try await image(data)
            XCTAssertEqual(result, expected, mode)
        }
    }

    @MainActor func testSoftMaskBackdropAndTransfer() async throws {
        func source(_ mode: String, _ options: String, bits: Int = 8, samples: String? = nil,
                    size: Int = 3, parameters: String = "", calculator: String? = nil,
                    range: String = "/Range [0 1]") -> Data {
            let color = options.contains("[1 0 0]") ? "DeviceRGB" : "DeviceGray"
            let ink = "0 g 20 25 10 20 re f q /Half gs 1 g 30 25 10 20 re f Q 1 g 40 25 10 20 re f"
            let bytes = samples ?? (bits == 16 ? "0000FFFF0000>" : "00FF00>")
            let function: String
            if let calculator {
                function = """
                    << /FunctionType 4 /Domain [0 1] \(range) /Length \(calculator.utf8.count) >>
                    stream
                    \(calculator)
                    endstream
                    """
            } else {
                function = """
                    << /FunctionType 0 /Domain [0 1] /Range [0 1] /Size [\(size)] /BitsPerSample \(bits) \(parameters)
                    /Length \(bytes.utf8.count) /Filter /ASCIIHexDecode >>
                    stream
                    \(bytes)
                    endstream
                    """
            }
            return fixture("/M gs 0 g 8 10 80 60 re f", annotation: """
                /Resources << /ExtGState << /M << /SMask << /S /\(mode) /G 10 0 R \(options) >> >>
                /Half << /ca .5 >> >> >>
                """, extraObjects: [
                    """
                    << /Type /XObject /Subtype /Form /BBox [18 20 58 50] /Length \(ink.utf8.count)
                    /Group << /S /Transparency /I true /CS /\(color) >> >>
                    stream
                    \(ink)
                    endstream
                    """,
                    function
                ])
        }
        func check(_ data: Data, _ expected: [Double], _ label: String, cut: Bool) async throws {
            let tile = try await PDFMetalDocument(data: data).render(page: 1, pixels: CGSize(width: 160, height: 120))
            var row = [UInt8](repeating: 0, count: 640)
            tile.texture.getBytes(&row, bytesPerRow: 640, from: MTLRegionMake2D(0, 70, 160, 1), mipmapLevel: 0)
            for (x, coverage) in zip([15, 25, 35, 45, 55, 65], expected + [cut ? 0 : expected[0]]) {
                XCTAssertEqual(Double(row[(x - 8) * 8]), (1 - coverage) * 255, accuracy: 2, "\(label) x=\(x) cut=\(cut)")
            }
        }
        let invert = "/TR << /FunctionType 2 /Domain [0 1] /C0 [1] /C1 [0] /N 1 >>"
        let square = "/TR << /FunctionType 2 /Domain [0 1] /N 2 >>"
        let stitch = """
            /TR << /FunctionType 3 /Domain [0 1] /Functions [11 0 R
            << /FunctionType 2 /Domain [0 2] /C0 [.25] /C1 [.5] /N 1 >>]
            /Bounds [.5] /Encode [.5 1 0 2] >>
            """
        let cases: [(String, Data, [Double])] = [
            ("spline", source("Luminosity", "/BC [.25] /TR 11 0 R", bits: 1, samples: "30>",
                size: 4, parameters: "/Order 3 /Encode [1 2]"), [0.203125, 0, 0.654296875, 1, 0.203125]),
            ("calc-alpha", source("Alpha", "/TR 11 0 R", calculator: "{ 1 exch sub }"), [1, 0, 0.5, 0, 1]),
            ("calc-gray", source("Luminosity", "/BC [.5] /TR 11 0 R",
                calculator: "{ dup .4 lt { pop -1 } { dup mul } ifelse }"), [0.25, 0, 0.5625, 1, 0.25]),
            ("calc-stitch", source("Alpha", stitch, calculator: "{ dup mul }"), [0.25, 0.75, 0.25, 0.75, 0.25]),
            ("rgb", source("Luminosity", "/BC [1 0 0]"), [0.3, 0, 0.65, 1, 0.3]),
            ("square", source("Luminosity", "/BC [.5] " + square), [0.25, 0, 0.5625, 1, 0.25]),
            ("inverse", source("Alpha", invert), [1, 0, 0.5, 0, 1]),
            ("inverse-gray", source("Luminosity", "/BC [1] " + invert), [0, 1, 0, 0, 0]),
            ("sample8", source("Alpha", "/TR 11 0 R"), [0, 0, 1, 0, 0]),
            ("sample16", source("Luminosity", "/TR 11 0 R", bits: 16), [0, 0, 1, 0, 0]),
            ("stitched", source("Alpha", stitch), [1, 0.75, 0.25, 0.75, 1]),
            ("reversed", source("Luminosity", "/TR 11 0 R", samples: "0033FF>",
                parameters: "/Encode [2 0] /Decode [.8 .2]"), [0.2, 0.2, 0.68, 0.8, 0.2]),
            ("packed12", source("Alpha", "/TR 11 0 R", bits: 12, samples: "000FFF0000>"), [0, 0, 1, 0, 0]),
            ("large", source("Alpha", "/TR 11 0 R", samples: String(repeating: "00", count: 4096) + "FF>",
                size: 4097), [0, 1, 0, 1, 0])
        ]
        for (label, data, expected) in cases {
            try await check(data, expected, label, cut: false)
            let copy = try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 62, y: 30, width: 6, height: 10)]], style: .erase)
            try await check(copy.data, expected, label, cut: true)
            XCTAssertTrue(try program(copy.data).masks.isEmpty)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("transfer-\(label).pdf"))
            }
        }
        for (bits, samples) in [(1, "40>"), (2, "30>"), (4, "0F00>"), (12, "000FFF0000>"),
                                (24, "000000FFFFFF000000>"), (32, "00000000FFFFFFFF00000000>")] {
            let page = try program(source("Alpha", "/TR 11 0 R", bits: bits, samples: samples))
            let table = try XCTUnwrap(page.masks.first?.transfer).coverageTable
            for i in 0...255 {
                XCTAssertEqual(table[i], Float(min(i, 255 - i) * 2) / 255, accuracy: 1e-6)
            }
        }
        for code in ["{ dup }", "{ pop true }", "{ dup .7 gt { 0 div } if }", "{ false { file } if }"] {
            XCTAssertThrowsError(try program(source("Alpha", "/TR 11 0 R", calculator: code)), code)
        }
        XCTAssertThrowsError(try program(source("Alpha", "/TR 11 0 R", calculator: "{ }", range: "")))
        let overshoot = try program(source("Alpha", "/TR 11 0 R", samples: "0000FFFF>", size: 4,
            parameters: "/Order 3 /Decode [.25 .75]"))
        let spline = try XCTUnwrap(overshoot.masks.first?.transfer)
        var unused = 0
        XCTAssertEqual(try spline.evaluate(1.0 / 6, budget: &unused), 0.21875, accuracy: 1e-10)
        XCTAssertEqual(try spline.evaluate(5.0 / 6, budget: &unused), 0.78125, accuracy: 1e-10)
        XCTAssertThrowsError(try program(source("Alpha", "/TR 11 0 R", parameters: "/Order 2")))
        let direct = try program(source("Alpha", "/TR 11 0 R", calculator: "{ dup mul }"))
        let transfer = try XCTUnwrap(direct.masks.first?.transfer)
        XCTAssertEqual(transfer.coverageTable.count, 256)
        for i in 0...255 {
            let x = Double(i) / 255
            XCTAssertEqual(transfer.coverageTable[i], Float(x * x), accuracy: 1e-7)
        }
        var budget = 2
        XCTAssertEqual(try transfer.evaluate(0.5, budget: &budget), 0.25)
        XCTAssertThrowsError(try transfer.evaluate(0.5, budget: &budget))
        // A failure between two 8-bit samples must not pass through native redaction.
        let invalid = source("Alpha", "/TR 11 0 R", calculator: "{ dup .5 eq { 0 div } if }")
        let exact = try XCTUnwrap(program(invalid).masks.first?.transfer)
        var remaining = 100
        XCTAssertThrowsError(try exact.evaluate(0.5, budget: &remaining))
        XCTAssertThrowsError(try PDFRedactedCopy(source: invalid, pageCount: 1,
            regions: [1: [CGRect(x: 62, y: 30, width: 6, height: 10)]], style: .erase))
        var nested = "<< /FunctionType 2 /Domain [0 1] /N 2 >>"
        for _ in 0..<8 {
            nested = "<< /FunctionType 3 /Domain [0 1] /Functions [\(nested)] /Bounds [] /Encode [0 1] >>"
        }
        XCTAssertThrowsError(try program(source("Alpha", "/TR " + nested)))
        XCTAssertThrowsError(try program(source("Alpha", stitch.replacingOccurrences(of: "[.5]", with: "[1]"))))
        XCTAssertThrowsError(try program(source("Alpha", "/TR 11 0 R", bits: 4, samples: "0F>")))
        XCTAssertThrowsError(try program(source("Alpha", "/TR 11 0 R", bits: 3)))
        XCTAssertThrowsError(try program(source("Alpha", "/TR << /FunctionType 2 /Domain [0 1] /N -1 >>")))
    }

    @MainActor func testSoftMaskNestedNativeGroups() async throws {
        func form(_ body: String) -> String {
            """
            << /Type /XObject /Subtype /Form /BBox [0 0 96 80] /Length \(body.utf8.count)
            /Group << /S /Transparency /I true /CS /DeviceRGB >> >>
            stream
            \(body)
            endstream
            """
        }
        func source(_ outer: String, angle: Int, ink: String = "0 g 10 10 70 60 re f",
                    center: String = "/Half gs 0 g 18 25 20 25 re f") -> Data {
            fixture("q /Outer gs \(ink) Q 66 24 6 6 re f", rotation: angle, annotation: """
                /Resources << /ExtGState <<
                /Outer << /SMask << /S /Luminosity /G 10 0 R >> >>
                /Inner << /SMask << /S /Alpha /G 11 0 R >> >>
                /Center << /SMask << /S /Alpha /G 12 0 R >> >>
                /Half << /ca .5 >> >>
                /XObject << /Pair 13 0 R /Image 8 0 R >> /Font << /F 6 0 R >> >>
                """, rgb: true, baseFont: "Helvetica", extraObjects: [
                    form(outer), form("/Center gs 0 g 18 25 40 25 re f"), form(center),
                    form("1 g 18 25 14 25 re f 24 25 34 25 re f")
                ])
        }
        let mark = CGRect(x: 73, y: 58, width: 4, height: 5)
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for rotation in [0, 90, 180, 270] {
            for (body, expected) in [("/Inner gs /Half gs /Pair Do", 191),
                                     ("1 g 18 25 40 25 re f /Inner gs 0 g 18 25 40 25 re f", 128),
                                     ("/Inner gs 1 g 18 25 40 25 re f 18 25 40 25 re f", 64)] {
                let data = source(body, angle: rotation)
                XCTAssertEqual(try program(data).masks.count, 3)
                let copy = try PDFRedactedCopy(source: data, pageCount: 1, regions: [1: [mark]], style: .erase)
                XCTAssertTrue(try program(copy.data).masks.isEmpty)
                let before = try await pixels(data), after = try await pixels(copy.data)
                XCTAssertEqual(before.count, after.count)
                var worst = 0
                for i in before.indices { worst = max(worst, abs(Int(before[i]) - Int(after[i]))) }
                XCTAssertLessThanOrEqual(worst, 2, "\(body) angle \(rotation)")
                if rotation == 0 {
                    for x in [20, 27, 35] {
                        let index = ((70 - 36) * 3 * 240 + (x - 8) * 3) * 4
                        XCTAssertEqual(Double(after[index]), Double(expected), accuracy: 2)
                    }
                }
            }
        }
        // A removed glyph two levels down must not uncover the black
        // page fill through the white backdrop of the outer luminosity mask.
        let dark = source("1 g 18 25 40 25 re f /Inner gs 0 g 18 25 40 25 re f", angle: 0,
                          center: "BT /F 24 Tf 20 30 Td (A) Tj ET")
        let removed = try PDFRedactedCopy(source: dark, pageCount: 1,
            regions: [1: [CGRect(x: 26, y: 40, width: 1, height: 1)]], style: .erase)
        let bytes = try await pixels(removed.data)
        XCTAssertEqual(bytes[((70 - 34) * 3 * 240 + (30 - 8) * 3) * 4], 255)
        XCTAssertEqual(bytes[((70 - 34) * 3 * 240 + (42 - 8) * 3) * 4], 0)

        let original = source("/Inner gs 1 g 18 25 40 25 re f", angle: 0,
            ink: "q 40 0 0 12 18 25 cm /Image Do Q BT /F 10 Tf 42 38 Td (AB) Tj ET",
            center: "/Half gs 18 25 20 25 re f")
        let copy = try PDFRedactedCopy(source: original, pageCount: 1, regions: [1: [mark]], style: .blackout)
        let clean = try program(copy.data)
        XCTAssertTrue(clean.masks.isEmpty)
        XCTAssertTrue(clean.glyphs.isEmpty)
        XCTAssertEqual(clean.resources.images.values.first?.bytes, [18, 52, 86, 255, 0, 0, 0, 0])
        let visible = try await pixels(copy.data)
        let reference = try await pixels(original)
        let offset = ((70 - 30) * 3 * 240 + (24 - 8) * 3) * 4
        for i in offset..<(offset + 3) {
            XCTAssertEqual(Double(visible[i]), Double(reference[i]), accuracy: 2)
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("nested-mask.pdf"))
        }
    }

    @MainActor func testSoftMaskNativeVectorRegions() async throws {
        let outside = CGRect(x: 76, y: 58, width: 4, height: 5)
        let cases = [
            ("Alpha", "/Half gs 18 25 18 20 re f 28 25 17 20 re f"),
            ("Luminosity", "1 0 0 rg 18 25 27 20 re f 0 g 28 25 8 20 re f"),
            ("Alpha", "q 18 25 20 20 re W n 0 g 10 10 50 50 re f Q"),
            ("Luminosity", ".5 g 18 25 20 20 re f"),
            ("Alpha", "2 w 18 30 m 38 30 l S")
        ]
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for angle in [0, 90, 180, 270] {
            for (mode, mask) in cases {
                let original = softMaskPage("/Mask gs /Layer Do /Clear gs 60 35 5 5 re f",
                                            mode: mode, mask: mask, rotation: angle)
                let copy = try PDFRedactedCopy(source: original, pageCount: 1,
                    regions: [1: [outside]], style: .erase)
                let clean = try program(copy.data)
                XCTAssertTrue(clean.masks.isEmpty)
                XCTAssertTrue(clean.resources.images.isEmpty)
                let before = try await pixels(original), after = try await pixels(copy.data)
                XCTAssertEqual(before.count, after.count)
                var worst = 0
                for i in before.indices { worst = max(worst, abs(Int(before[i]) - Int(after[i]))) }
                XCTAssertLessThanOrEqual(worst, 2, "\(mode) \(mask) angle \(angle)")
                if angle == 0, mask.hasPrefix("/Half"), let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mask-overlap.pdf"))
                }
            }
        }
        // Removing a dark mask glyph must not reveal the ink under its box.
        let dark = softMaskPage("/Mask gs 10 15 60 45 re f", mode: "Luminosity",
                                mask: "1 g 10 15 60 45 re f 0 g BT /F 24 Tf 20 30 Td (A) Tj ET")
        let removed = try PDFRedactedCopy(source: dark, pageCount: 1,
            regions: [1: [CGRect(x: 26, y: 40, width: 1, height: 1)]], style: .erase)
        let bytes = try await pixels(removed.data)
        func sample(_ x: Int, _ y: Int) -> UInt8 { bytes[((70 - y) * 3 * 240 + (x - 8) * 3) * 4] }
        XCTAssertEqual(sample(30, 34), 255)
        XCTAssertEqual(sample(42, 34), 0)
        let image = softMaskPage("/Mask gs /Layer Do", mask: "q 30 0 0 10 18 25 cm /Image Do Q")
        XCTAssertNoThrow(try PDFRedactedCopy(source: image, pageCount: 1, regions: [1: [outside]], style: .erase))
        let empty = softMaskPage("/Mask gs /Layer Do", mask: "BT /F 10 Tf 7 Tr 20 30 Td (A) Tj ET")
        XCTAssertNoThrow(try PDFRedactedCopy(source: empty, pageCount: 1, regions: [1: [outside]], style: .erase))
    }

    @MainActor func testSoftMaskTextClipRedaction() async throws {
        let outside = CGRect(x: 75, y: 56, width: 1, height: 1)
        let first = CGRect(x: 23, y: 36, width: 1, height: 1)
        let both = CGRect(x: 22, y: 36, width: 34, height: 1)
        func ink(_ data: Data) async throws -> [Int] {
            let page = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            let pixels = try XCTUnwrap(page.dataProvider?.data) as Data
            return [18..<40, 44..<66, 70..<74].map { range in
                var count = 0
                for row in 60..<132 {
                    for col in ((range.lowerBound - 8) * 3)..<((range.upperBound - 8) * 3) {
                        if pixels[(row * 240 + col) * 4] < 128 { count += 1 }
                    }
                }
                return count
            }
        }
        for mode in 4...7 {
            let mask = """
                q 17 26 50 24 re W n 2 w BT /F 24 Tf \(mode) Tr 20 30 Td (H) Tj 26 0 Td [(H)] TJ ET
                8 10 80 60 re f Q 70 30 4 12 re f
                """
            let source = softMaskPage("q /Mask gs 8 10 80 60 re f Q", mask: mask)
            let scene = try program(source)
            XCTAssertTrue(scene.textClips.isEmpty)
            XCTAssertEqual(scene.masks.first?.textClips.values.first?.count, 2)
            let original = try await ink(source)
            XCTAssertGreaterThan(original[0], 200)
            XCTAssertGreaterThan(original[1], 200)
            XCTAssertGreaterThan(original[2], 200)
            var cases = [("kept", outside), ("first", first), ("both", both)]
            if mode == 5 || mode == 6 {
                cases.append(("edge", CGRect(x: 21.2, y: 36, width: 0.1, height: 1)))
            }
            for (label, cut) in cases {
                let clean = try PDFRedactedCopy(source: source, pageCount: 1, regions: [1: [cut]], style: .erase).data
                let saved = try program(clean)
                XCTAssertTrue(saved.masks.isEmpty && saved.glyphs.isEmpty && saved.resources.images.isEmpty)
                let counts = try await ink(clean)
                XCTAssertEqual(counts[0] > 200, label == "kept", "\(mode) \(label)")
                if label != "kept" { XCTAssertEqual(counts[0], 0, "\(mode) \(label)") }
                XCTAssertEqual(counts[1] > 200, label != "both")
                if label == "both" { XCTAssertEqual(counts[1], 0) }
                XCTAssertEqual(counts[2], original[2])
                if label == "first", let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mask-clip-\(mode).pdf"))
                }
            }
        }
        let dark = softMaskPage("/Mask gs 8 10 80 60 re f", mode: "Luminosity",
            mask: "1 g 8 10 80 60 re f BT /F 24 Tf 7 Tr 20 30 Td (H) Tj ET 0 g 8 10 80 60 re f")
        let removed = try PDFRedactedCopy(source: dark, pageCount: 1, regions: [1: [first]], style: .erase)
        let page = try await PDFMetalDocument(data: removed.data).pageImage(page: 1, width: 160)
        let pixels = try XCTUnwrap(page.dataProvider?.data) as Data
        func sample(_ x: Int) -> UInt8 { pixels[((70 - 40) * 320 + (x - 8) * 2) * 4] }
        XCTAssertEqual(sample(29), 255)
        XCTAssertEqual(sample(50), 0)
    }

    @MainActor func testSoftMaskImageCellsAndHiddenSamples() async throws {
        func sample(_ mode: String, angle: Int, secret: String, smooth: Bool = false) -> Data {
            let mask = "q 48 0 0 24 16 24 cm /Pixels Do Q"
            let rgb = "ff000000ff0000ff00" + String(repeating: secret, count: 3)
                + "0000ffffffffffffff" + String(repeating: secret, count: 3) + ">"
            let alpha = "ff8080" + secret + "ff00ff" + secret + ">"
            func image(_ bytes: String, _ fields: String) -> String {
                """
                << /Type /XObject /Subtype /Image /Width 4 /Height 2 /BitsPerComponent 8
                /Filter /ASCIIHexDecode /Length \(bytes.utf8.count) \(fields) >>
                stream
                \(bytes)
                endstream
                """
            }
            return fixture("/Mask gs 0 g 8 10 80 60 re f", rotation: angle, annotation: """
                /Resources << /ExtGState << /Mask << /SMask << /S /\(mode) /G 10 0 R >> >> >>
                /XObject << /Pixels 11 0 R >> >>
                """, extraObjects: [
                    """
                    << /Type /XObject /Subtype /Form /BBox [0 0 96 80] /Length \(mask.utf8.count)
                    /Group << /S /Transparency /I true /CS /DeviceRGB >> >>
                    stream
                    \(mask)
                    endstream
                    """,
                    image(rgb, "/ColorSpace /DeviceRGB /SMask 12 0 R /Interpolate \(smooth)"),
                    image(alpha, "/ColorSpace /DeviceGray")
                ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        // Align the effective cut (including the 0.01 pt safety margin)
        // with the final image column at every page rotation.
        let column = CGRect(x: 52, y: 24, width: 12, height: 24)
        let mark = column.insetBy(dx: 0.01, dy: 0.01)
        for mode in ["Alpha", "Luminosity"] {
            for angle in [0, 90, 180, 270] {
                var outputs = [Data]()
                var documents = [Data]()
                for secret in ["40", "c0"] {
                    let data = sample(mode, angle: angle, secret: secret)
                    let copy = try PDFRedactedCopy(source: data, pageCount: 1, regions: [1: [mark]], style: .erase)
                    let scene = try program(copy.data)
                    XCTAssertTrue(scene.masks.isEmpty)
                    XCTAssertTrue(scene.resources.images.isEmpty)
                    let before = try await pixels(data), after = try await pixels(copy.data)
                    outputs.append(after)
                    documents.append(copy.data)
                    let geometry = try program(data).geometry
                    let scale = 240 / geometry.size.width
                    let cut = column.applying(geometry.userToPage).applying(CGAffineTransform(scaleX: scale, y: scale))
                    var worst = 0
                    for i in stride(from: 0, to: after.count, by: 4) {
                        let point = CGPoint(x: CGFloat(i / 4 % 240) + 0.5, y: CGFloat(i / 4 / 240) + 0.5)
                        let expected = cut.contains(point) ? 255 : Int(before[i])
                        worst = max(worst, abs(expected - Int(after[i])))
                    }
                    XCTAssertLessThanOrEqual(worst, 2, "\(mode) rotation \(angle)")
                    if angle == 0 {
                        func gray(_ x: Int, _ y: Int) -> Double { Double(after[((70 - y) * 3 * 240 + (x - 8) * 3) * 4]) }
                        XCTAssertEqual(gray(22, 42), mode == "Alpha" ? 0 : 178.5, accuracy: 2)
                        XCTAssertEqual(gray(34, 42), mode == "Alpha" ? 127 : 179.48, accuracy: 2)
                        XCTAssertEqual(gray(34, 30), 255)
                        XCTAssertEqual(gray(46, 30), 0)
                        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                            try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("cells-\(mode)-\(secret).pdf"))
                        }
                    }
                }
                XCTAssertEqual(outputs[0], outputs[1])
                XCTAssertEqual(documents[0], documents[1], "Covered mask samples must not survive in PDF resources")
            }
        }
        XCTAssertThrowsError(try PDFRedactedCopy(source: sample("Luminosity", angle: 0, secret: "40", smooth: true),
            pageCount: 1, regions: [1: [mark]], style: .erase))
    }

    @MainActor func testSoftMaskEditingAndImages() async throws {
        let body = "/Mask gs q 40 0 0 10 18 25 cm /Image Do Q BT /F 10 Tf 18 38 Td (AB) Tj ET"
        let data = softMaskPage(body, mask: "0 g 18 25 20 25 re f BT /F 10 Tf 20 30 Td (AA) Tj ET")
        XCTAssertEqual(try program(data).glyphs.count, 2)
        XCTAssertEqual(try PDFReadingSnapshot(data: data).text(1).text, "AB")
        let editor = try PDFEditingDocument(data: data)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "BA")
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        for source in [data, saved] {
            let tile = try await PDFMetalDocument(data: source).render(page: 1, pixels: CGSize(width: 80, height: 60))
            var bytes = [UInt8](repeating: 0, count: 4)
            tile.texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(12, 40, 1, 1), mipmapLevel: 0)
            XCTAssertEqual(bytes, [0, 0, 0, 255])
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("soft-mask-edited.pdf"))
        }
        let copy = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 21, y: 40, width: 1, height: 1)]], style: .erase, resolution: .native)
        let scene = try program(copy.data)
        XCTAssertTrue(scene.masks.isEmpty)
        XCTAssertTrue(scene.glyphs.isEmpty)
        XCTAssertEqual(try PDFReadingSnapshot(data: copy.data).text(1).text, "")
        let cleanImage = try XCTUnwrap(scene.resources.images.values.first)
        XCTAssertEqual(cleanImage.bytes, [0, 0, 0, 255, 0, 0, 0, 0])
        _ = try await PDFMetalDocument(data: copy.data).pageImage(page: 1, width: 240)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mask-redacted.pdf"))
        }
        for options in ["/TR /Unknown", "/BC [1 0]", "/BC [1.5]"] {
            XCTAssertThrowsError(try program(softMaskPage(body, mode: "Luminosity", options: options)))
        }
        XCTAssertThrowsError(try program(softMaskPage(body, mask: "/Mask gs")))
    }

    private func transparencyPage(_ content: String, rotation: Int = 0, pageGroup: String = "/CS /DeviceRGB",
                                  group: String = "/I true /CS /DeviceRGB",
                                  state: String = "/ca .5 /CA .25 /BM /Normal /SMask /None",
                                  form: String = "1 0 0 rg 0 0 20 20 re f 10 0 20 20 re f") -> Data {
        let fields = """
            /Group << /Type /Group /S /Transparency \(pageGroup) >>
            /Resources << /ExtGState << /Half << /Type /ExtGState \(state) >> >>
            /XObject << /Layer 10 0 R /Image 8 0 R >> /Font << /F 6 0 R >> >>
            """
        let object = """
            << /Type /XObject /Subtype /Form /BBox [0 0 30 20] /Length \(form.utf8.count)
            /Group << /S /Transparency \(group) >> >>
            stream
            \(form)
            endstream
            """
        return fixture(content, rotation: rotation, annotation: fields, baseFont: "Helvetica", extraObjects: [object])
    }

    @MainActor func testCompositeOverprintFlags() async throws {
        func pixels(_ body: String, _ flags: String) async throws -> Data {
            let data = transparencyPage(body, state: "/ca .5 /CA .75 " + flags)
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let body = "q /Half gs 1 0 0 rg 20 20 30 24 re B 0 0 1 rg 30 22 20 15 re f Q BT /F 12 Tf 20 50 Td (AB) Tj ET"
        let expected = try await pixels(body, "")
        for flags in ["/OP true /OPM 1", "/op true /OP false", "/AIS true",
                      "/OP true /op true /OPM 0 /AIS false /BM /Normal /SMask /None"] {
            let output = try await pixels(body, flags)
            XCTAssertEqual(output, expected, flags)
            let data = transparencyPage(body, state: flags)
            XCTAssertEqual(try PDFReadingSnapshot(data: data).text(1).text, "AB")
        }
    }

    @MainActor func testTransparencyGroupAppliesOpacityOnlyOnce() async throws {
        let content = "q /Half gs 1 0 0 1 18 25 cm /Layer Do Q 0 0 1 rg 58 25 10 20 re f"
        for angle in [0, 90, 180, 270] {
            let control = fixture("q /A gs 1 0 0 rg 18 25 30 20 re f Q 0 0 1 rg 58 25 10 20 re f", rotation: angle)
            let expected = try await PDFMetalDocument(data: control).pageImage(page: 1, width: 240)
            for group in ["/I true /CS /DeviceRGB", "/I true /CS /DeviceCMYK",
                          "/I false /K false", "/I true /K true", "/I false /K true"] {
                let data = transparencyPage(content, rotation: angle, group: group)
                let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
                XCTAssertEqual(try XCTUnwrap(image.dataProvider?.data) as Data,
                               try XCTUnwrap(expected.dataProvider?.data) as Data, "\(group) \(angle)")
            }
        }
        let source = transparencyPage(content + " BT /F 10 Tf 18 54 Td (AB) Tj ET", group: "/I true /K true")
        let reader = try PDFReadingDocument(data: source)
        let hits = try await reader.find("AB")
        XCTAssertEqual(hits.count, 1)
        let editor = try PDFEditingDocument(data: source)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "BA")
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 240)
        let redacted = try PDFRedactedCopy(source: saved, pageCount: 1,
            regions: [1: [CGRect(x: 20, y: 27, width: 4, height: 6)]], style: .blackout, resolution: .native)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("group-edited.pdf"))
            try redacted.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("group-redacted.pdf"))
        }
        let reopened = try program(redacted.data)
        XCTAssertTrue(reopened.glyphs.isEmpty)
        _ = try await PDFMetalDocument(data: redacted.data).pageImage(page: 1, width: 240)
    }

    @MainActor func testCompactFormMatchesGeneralInterpreter() async throws {
        let form = """
        q -1.25 2 27.5 25 re W n /Ink cs .4 scn /Half gs
        q .984375 .03125 -.0625 1.125 2.5 -0 cm
        q 1 0 0 1 -1.25 .125 cm
        0 0 m 1 18.25 14.4 26 23 24 c 23 0 l h 6 6 6 7 re f*
        Q Q Q
        """
        let resources = """
            /Resources << /XObject << /Layer 10 0 R >> /ExtGState << /Half 11 0 R >>
            /ColorSpace << /Ink [/DeviceN [/Black] /DeviceCMYK 12 0 R] >> >>
            """
        let tint = "<< /FunctionType 2 /Domain [0 1] /C0 [0 0 0 0] /C1 [0 0 0 1] /N 1 >>"
        func render(_ stream: String) async throws -> Data {
            let layer = """
            << /Type /XObject /Subtype /Form /BBox [-2 0 30 30] /Length \(stream.utf8.count) >>
            stream
            \(stream)
            endstream
            """
            let data = fixture("/Half gs q 1 0 0 1 12 16 cm /Layer Do Q q 1 0 0 1 26 24 cm /Layer Do Q",
                               annotation: resources, extraObjects: [layer, "<< /ca .5 /BM /Multiply >>", tint])
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 257)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let compact = try await render(form)
        let general = try await render("% Use the general lexer for this stream\n" + form)
        XCTAssertEqual(compact, general)
    }

    @MainActor func testNonIsolatedCMYKGroupBlendsWithPageBackdrop() async throws {
        let paint = "1 0 0 rg 20 20 20 20 re f"
        let body = "/Inner gs " + paint
        let page = "0 1 1 rg 10 10 40 40 re f "
        let resources = """
            /Resources << /XObject << /Layer 10 0 R >> /ExtGState <<
              /Outer << /ca .5 >> /Inner << /ca .4 /BM /Multiply >> /Direct << /ca .2 /BM /Multiply >>
            >> >>
            """
        let form = """
            << /Type /XObject /Subtype /Form /BBox [0 0 80 60] /Length \(body.utf8.count)
               /Group << /S /Transparency /CS /DeviceCMYK /I false >> >>
            stream
            \(body)
            endstream
            """
        func pixels(_ commands: String) async throws -> Data {
            let data = fixture(page + commands, annotation: resources, extraObjects: [form])
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let direct = try await pixels("/Direct gs " + paint)
        let grouped = try await pixels("/Outer gs /Layer Do")
        XCTAssertEqual(grouped, direct)
    }

    @MainActor func testSingleInkDeviceNImageInCMYKTransparencyGroup() async throws {
        let function = "<< /FunctionType 2 /Domain [0 1] /C0 [0 0 0 0] /C1 [0 0 0 1] /N 1 >>"
        func pixels(_ space: String) async throws -> Data {
            let data = fixture("q 60 0 0 30 18 24 cm /Ink Do Q", annotation: """
                /Group << /S /Transparency /CS /DeviceCMYK >>
                /Resources << /XObject << /Ink 10 0 R >> >>
                """, extraObjects: ["""
                << /Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 8
                   /ColorSpace \(space) /SMask 11 0 R /Filter /ASCIIHexDecode /Length 5 >>
                stream
                FFFF>
                endstream
                """, """
                << /Type /XObject /Subtype /Image /Width 2 /Height 1 /BitsPerComponent 8
                   /ColorSpace /DeviceGray /Filter /ASCIIHexDecode /Length 5 >>
                stream
                FF80>
                endstream
                """])
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let separation = try await pixels("[/Separation /Black /DeviceCMYK \(function)]")
        let deviceN = try await pixels("[/DeviceN [/Black] /DeviceCMYK \(function) << /Subtype /NChannel >>]")
        XCTAssertEqual(deviceN, separation)
        XCTAssertTrue(deviceN.contains { $0 < 128 })
    }

    @MainActor func testTransparencyBlendModesAndImageAlpha() async throws {
        func pixel(_ data: Data, x: Int = 22) async throws -> [UInt8] {
            let tile = try await PDFMetalDocument(data: data).render(page: 1, pixels: CGSize(width: 80, height: 60))
            var bytes = [UInt8](repeating: 0, count: 4)
            tile.texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(x, 35, 1, 1), mipmapLevel: 0)
            return bytes
        }
        let prefix = "0 0 1 rg 8 10 80 60 re f /Half gs "
        for (mode, color): (String, [UInt8]) in [
            ("Normal", [0,0,255,255]), ("Multiply", [0,0,0,255]), ("Screen", [255,0,255,255]),
            ("Darken", [0,0,0,255]), ("Lighten", [255,0,255,255]), ("Overlay", [255,0,0,255])
        ] {
            for operation in ["1 0 0 rg 18 25 30 20 re f", "1 0 0 1 18 25 cm /Layer Do",
                              "q 25 20 20 25 re W n 1 0 0 rg 18 25 30 20 re f Q",
                              "q 25 20 20 25 re W n 1 0 0 1 18 25 cm /Layer Do Q"] {
                let data = transparencyPage(prefix + operation, state: "/BM [/\(mode) /Normal] /AIS false /TK true")
                let result = try await pixel(data)
                XCTAssertEqual(result, color, mode + " " + operation)
                if operation.hasPrefix("q ") {
                    let untouched = try await pixel(data, x: 13)
                    XCTAssertEqual(untouched, [255, 0, 0, 255], mode)
                }
            }
        }
        let image = transparencyPage("/Half gs 40 0 0 20 18 25 cm /Image Do")
        let gray = try await pixel(image)
        for c in gray.prefix(3) { XCTAssertEqual(Int(c), 128, accuracy: 1) }
        XCTAssertEqual(gray.last, 255)
    }

    private var blendSamples: [(String, [Double])] {
        // Opaque RGB backdrop (0.2, 0.6, 0.8) and source (0.8, 0.4, 0.4).
        // Their luminosities are 0.502 and 0.52, saturations 0.6 and 0.4.
        return [
            ("Normal", [0.8, 0.4, 0.4]), ("Multiply", [0.16, 0.24, 0.32]),
            ("Screen", [0.84, 0.76, 0.88]), ("Overlay", [0.32, 0.52, 0.76]),
            ("Darken", [0.2, 0.4, 0.4]), ("Lighten", [0.8, 0.6, 0.8]),
            ("ColorDodge", [1, 1, 1]), ("ColorBurn", [0, 0, 0.5]),
            ("HardLight", [0.68, 0.48, 0.64]), ("SoftLight", [0.3488, 0.552, 0.768]),
            ("Difference", [0.6, 0.2, 0.4]), ("Exclusion", [0.68, 0.52, 0.56]),
            ("Hue", [0.922, 0.322, 0.322]), ("Saturation", [0.30066667, 0.56733333, 0.70066667]),
            ("Color", [0.782, 0.382, 0.382]), ("Luminosity", [0.218, 0.618, 0.818])
        ]
    }

    @MainActor func testGradientMasksInsideTransparencyGroups() async throws {
        func form(_ content: String) -> String {
            """
            << /Type /XObject /Subtype /Form /BBox [8 10 88 70] /Length \(content.utf8.count)
            /Group << /S /Transparency /I true /CS /DeviceRGB >> >>
            stream
            \(content)
            endstream
            """
        }
        func erase(_ source: Data) throws -> Data {
            try PDFRedactedCopy(source: source, pageCount: 1,
                regions: [1: [CGRect(x: 52, y: 32, width: 8, height: 16)]], style: .erase).data
        }
        for label in ["child", "group", "both"] {
            let layer = label != "child" ? "/Half gs /Fade gs /Child Do" : "/Half gs /Child Do"
            let child = label == "group" ? "8 10 54 60 re f 34 10 54 60 re f" : "/Fade gs 8 10 80 60 re f"
            let data = fixture("/OC /Ink BDC /Half gs /Layer Do EMC", annotation: """
                /Resources << /Properties << /Ink 13 0 R >>
                /ExtGState << /Fade << /SMask << /S /Luminosity /G 10 0 R >> >> /Half << /ca .5 >> >>
                /Shading << /Ramp << /ShadingType 2 /Coords [16 40 80 40] /ColorSpace /DeviceGray
                /Function << /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >> >> >>
                /XObject << /Layer 11 0 R /Child 12 0 R >> >>
                """, catalog: "/OCProperties << /OCGs [13 0 R] /D << /BaseState /ON >> >>",
                extraObjects: [form("/Ramp sh"), form(layer), form(child), "<< /Type /OCG /Name (Print) >>"])
            let clean = try erase(data)
            let again = try erase(clean)
            for (version, page) in [data, clean, again].enumerated() {
                let parsed = try program(page)
                XCTAssertTrue(parsed.resources.images.isEmpty)
                XCTAssertEqual(parsed.masks.count, label == "both" ? 2 : 1)
                let image = try await PDFMetalDocument(data: page).pageImage(page: 1, width: 160)
                let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
                for x in [12, 24, 40, 56, 72, 84] {
                    let blank = x < 16 || x >= 80 || (version != 0 && x == 56)
                    let t = (Double(x) + 0.25 - 16) / 64
                    let opacity = blank ? 0 : (label == "both" ? t * t : t) * 0.25
                    XCTAssertEqual(Double(bytes[60 * image.bytesPerRow + (x - 8) * 8]), (1 - opacity) * 255,
                                   accuracy: 2, "\(label) version \(version) x=\(x)")
                }
            }
            #if os(macOS)
            try checkProtectedBitmapPrint(data) { image, _ in
                let bytes = image.bytes
                for x in [12, 24, 40, 56, 72, 84] {
                    let t = Double(x - 16) / 64
                    let opacity = x < 16 || x >= 80 ? 0 : (label == "both" ? t * t : t) * 0.25
                    let index = (image.height / 2) * image.bytesPerRow + (x - 8) * image.width / 80 * 4
                    XCTAssertEqual(Double(bytes[index]), (1 - opacity) * 255, accuracy: 2, "\(label) print x=\(x)")
                }
            }
            #endif
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ramp-layer-\(label).pdf"))
            }
        }
    }

    @MainActor func testNestedGradientSoftMasks() async throws {
        func form(_ body: String) -> String {
            """
            << /Type /XObject /Subtype /Form /BBox [0 0 96 80] /Length \(body.utf8.count)
            /Group << /S /Transparency /I true /CS /DeviceRGB >> >>
            stream
            \(body)
            endstream
            """
        }
        func copy(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 53, y: 36, width: 6, height: 8)]], style: .erase).data
        }
        for mode in ["Alpha", "Luminosity"] {
            let original = fixture("q /Outer gs 0 g 8 10 80 60 re f Q", annotation: """
                /Resources << /ExtGState << /Outer << /SMask << /S /\(mode) /G 10 0 R >> >>
                /Inner << /SMask << /S /Luminosity /G 11 0 R >> >> /Half << /ca .5 >> >>
                /Shading << /Ramp << /ShadingType 2 /Coords [16 40 80 40] /ColorSpace /DeviceGray
                /Function << /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >> >> >>
                /XObject << /Layer 12 0 R >> >>
                """, extraObjects: [form("q 20 20 56 40 re W n /Half gs /Layer Do Q"),
                    form("/Ramp sh"), form("/Inner gs 1 0 0 rg 8 10 80 60 re f")])
            let clean = try copy(original)
            let again = try copy(clean)
            for (data, cut) in [(original, false), (clean, true), (again, true)] {
                let tile = try await PDFMetalDocument(data: data).render(page: 1, pixels: CGSize(width: 160, height: 120))
                var row = [UInt8](repeating: 0, count: 640)
                tile.texture.getBytes(&row, bytesPerRow: 640, from: MTLRegionMake2D(0, 60, 160, 1), mipmapLevel: 0)
                for x in [18, 24, 40, 56, 72, 78] {
                    let t = (Double(x) + 0.25 - 16) / 64
                    let light = t * 0.5 * (mode == "Alpha" ? 1 : 0.30)
                    let blank = x < 20 || x >= 76 || (cut && x == 56)
                    XCTAssertEqual(Double(row[(x - 8) * 8]), blank ? 255 : (1 - light) * 255,
                                   accuracy: 2, "\(mode) \(x) cut \(cut)")
                }
            }
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ramp-nested-\(mode).pdf"))
            }
        }
    }

    @MainActor func testGradientMaskTransfers() async throws {
        func erase(_ source: Data) throws -> Data {
            try PDFRedactedCopy(source: source, pageCount: 1,
                regions: [1: [CGRect(x: 53, y: 36, width: 6, height: 8)]], style: .erase).data
        }
        for label in ["inverse", "square"] {
            let inverse = label == "inverse"
            let geometry = inverse ? "/ShadingType 2 /Coords [16 40 80 40]" : "/ShadingType 3 /Coords [48 40 0 48 40 32]"
            let body = "/Half gs /Ramp sh"
            let calculator = "{ dup mul }"
            let transfer = inverse ? "<< /FunctionType 2 /Domain [0 1] /C0 [1] /C1 [0] /N 1 >>" : """
                << /FunctionType 4 /Domain [0 1] /Range [0 1] /Length \(calculator.utf8.count) >>
                stream
                \(calculator)
                endstream
                """
            let data = fixture("/OC /Ink BDC q /M gs 8 10 80 60 re f Q EMC", annotation: """
                /Resources << /Properties << /Ink 12 0 R >>
                /ExtGState << /M << /SMask << /S /Luminosity /G 10 0 R /TR 11 0 R >> >> >> >>
                """, catalog: "/OCProperties << /OCGs [12 0 R] /D << /BaseState /ON >> >>", extraObjects: ["""
                << /Type /XObject /Subtype /Form /BBox [8 10 88 70] /Length \(body.utf8.count)
                /Group << /S /Transparency /I true /CS /DeviceRGB >>
                /Resources << /ExtGState << /Half << /ca .5 >> >>
                /Shading << /Ramp << \(geometry) /ColorSpace /DeviceGray
                /Function << /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >> >> >> >> >>
                stream
                \(body)
                endstream
                """, transfer, "<< /Type /OCG /Name (Print) >>"])
            func gray(_ x: Double) -> Double {
                let t = inverse ? (x - 16) / 64 : abs(x - 48) / 32
                let input = (0...1).contains(t) ? t * 0.5 : 0
                return (inverse ? input : 1 - input * input) * 255
            }
            let clean = try erase(data)
            let again = try erase(clean)
            for (version, page) in [data, clean, again].enumerated() {
                let parsed = try program(page)
                XCTAssertTrue(parsed.resources.images.isEmpty)
                XCTAssertEqual(parsed.masks.count, 1)
                let image = try await PDFMetalDocument(data: page).pageImage(page: 1, width: 160)
                let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
                for x in [12, 24, 40, 56, 72, 84] {
                    let expected = version != 0 && x == 56 ? 255 : gray(Double(x) + 0.25)
                    XCTAssertEqual(Double(bytes[60 * image.bytesPerRow + (x - 8) * 8]), expected,
                                   accuracy: 2, "\(label) version \(version) x=\(x)")
                }
            }
            #if os(macOS)
            try checkProtectedBitmapPrint(data) { image, _ in
                let bytes = image.bytes
                for x in [12, 24, 40, 56, 72, 84] {
                    let index = (image.height / 2) * image.bytesPerRow + (x - 8) * image.width / 80 * 4
                    XCTAssertEqual(Double(bytes[index]), gray(Double(x)), accuracy: 2, "\(label) print x=\(x)")
                }
            }
            #endif
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ramp-transfer-\(label).pdf"))
            }
        }
    }

    @MainActor func testNativeGradientSoftMasks() async throws {
        func ramp(_ a: String, _ b: String) -> String {
            "<< /FunctionType 2 /Domain [0 1] /C0 [\(a)] /C1 [\(b)] /N 1 >>"
        }
        let continuous = ramp("1 0 0", "0 0 1")
        let steps = """
            << /FunctionType 3 /Domain [0 1] /Functions [\(ramp("1 0 0", "1 0 0")) \(ramp("0 1 0", "0 1 0"))]
            /Bounds [.5] /Encode [0 1 0 1] >>
            """
        func source(_ kind: String, _ geometry: String, _ function: String) -> Data {
            let body = "/Opacity gs /Ramp sh"
            return fixture("q /M gs 8 10 80 60 re f Q", annotation: """
                /Resources << /ExtGState << /M << /SMask << /S /\(kind) /G 10 0 R >> >> >> >>
                """, extraObjects: ["""
                << /Type /XObject /Subtype /Form /BBox [8 10 88 70] /Length \(body.utf8.count)
                /Group << /S /Transparency /I true /CS /DeviceRGB >>
                /Resources << /ExtGState << /Opacity << /ca .6 >> >>
                /Shading << /Ramp << \(geometry) /ColorSpace /DeviceRGB /Function \(function) >> >> >> >>
                stream
                \(body)
                endstream
                """])
        }
        func copy(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 53, y: 36, width: 6, height: 8)]], style: .erase).data
        }
        let axial = "/ShadingType 2 /Coords [16 40 80 40]"
        let radial = "/ShadingType 3 /Coords [48 40 0 48 40 32]"
        for (label, geometry) in [("axial", axial), ("radial", radial)] {
            for kind in ["Alpha", "Luminosity"] {
                let original = source(kind, geometry, kind == "Alpha" ? continuous : steps)
                let clean = try copy(original)
                XCTAssertTrue(try program(clean).masks.isEmpty)
                for (data, cut) in [(original, false), (clean, true)] {
                    let tile = try await PDFMetalDocument(data: data).render(page: 1, pixels: CGSize(width: 160, height: 120))
                    var row = [UInt8](repeating: 0, count: 640)
                    tile.texture.getBytes(&row, bytesPerRow: 640, from: MTLRegionMake2D(0, 60, 160, 1), mipmapLevel: 0)
                    for x in [12, 24, 40, 56, 72, 84] {
                        let first = label == "axial" ? x < 48 : abs(x - 48) < 16
                        let light = kind == "Alpha" ? 1 : first ? 0.30 : 0.59
                        let blank = x < 16 || x >= 80 || (cut && x == 56)
                        let gray = blank ? 255.0 : (1 - 0.6 * light) * 255
                        XCTAssertEqual(Double(row[(x - 8) * 8]), gray, accuracy: 2, "\(label) \(kind) \(x) cut \(cut)")
                    }
                }
                if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mask-shading-\(kind)-\(label).pdf"))
                }
            }
        }
        for (label, geometry) in [("axial", axial), ("radial", radial)] {
            let original = source("Luminosity", geometry, continuous)
            let clean = try copy(original)
            let again = try copy(clean)
            for (data, cut) in [(original, false), (clean, true), (again, true)] {
                let scene = try program(data)
                XCTAssertEqual(scene.masks.count, 1)
                XCTAssertTrue(scene.resources.images.isEmpty)
                let tile = try await PDFMetalDocument(data: data).render(page: 1, pixels: CGSize(width: 160, height: 120))
                var row = [UInt8](repeating: 0, count: 640)
                tile.texture.getBytes(&row, bytesPerRow: 640, from: MTLRegionMake2D(0, 60, 160, 1), mipmapLevel: 0)
                for x in [12, 24, 40, 56, 72, 84] {
                    let t = label == "axial" ? Double(x - 16) / 64 : Double(abs(x - 48)) / 32
                    let light = (0.30 - 0.19 * t) * 0.6
                    let blank = x < 16 || x >= 80 || (cut && x == 56)
                    XCTAssertEqual(Double(row[(x - 8) * 8]), blank ? 255 : (1 - light) * 255,
                                   accuracy: 2, "\(label) \(x) cut \(cut)")
                }
            }
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ramp-\(label).pdf"))
            }
        }
        let hidden = """
            << /FunctionType 3 /Domain [0 1] /Functions [\(continuous) \(ramp("0 1 0", "0 1 0")) \(continuous)]
            /Bounds [.4 .6] /Encode [0 1 0 1 0 1] >>
            """
        let stripped = try PDFRedactedCopy(source: source("Luminosity", axial, hidden), pageCount: 1,
            regions: [1: [CGRect(x: 40, y: 10, width: 16, height: 60)]], style: .erase).data
        XCTAssertEqual(try program(stripped).masks.count, 1)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try stripped.write(to: URL(fileURLWithPath: dir).appendingPathComponent("ramp-hidden.pdf"))
        }
    }

    @MainActor func testSoftMaskBlendRedaction() async throws {
        // Adjacent fields exercise opaque, chained, partial and absent backdrops.
        let ink = """
            .2 .6 .8 rg 10 20 30 30 re f q /Half gs 40 20 10 30 re f Q
            .8 .4 .4 rg q /Mix gs 20 20 20 30 re f Q q /Partial gs 40 20 30 30 re f Q
            /Multiply gs .4 .8 .2 rg 30 20 10 30 re f
            """
        for (mode, rgb) in blendSamples {
            for kind in ["Alpha", "Luminosity"] {
                let source = fixture("q /M gs 8 10 80 60 re f Q", annotation: """
                    /Resources << /ExtGState << /M << /SMask << /S /\(kind) /G 10 0 R >> >>
                    /Half << /ca .5 >> /Mix << /BM /\(mode) >> /Partial << /BM /\(mode) /ca .6 >>
                    /Multiply << /BM /Multiply >> >> >>
                    """, extraObjects: ["""
                    << /Type /XObject /Subtype /Form /BBox [8 10 88 70] /Length \(ink.utf8.count)
                    /Group << /S /Transparency /I true /CS /DeviceRGB >> >>
                    stream
                    \(ink)
                    endstream
                    """])
                let clean = try PDFRedactedCopy(source: source, pageCount: 1,
                    regions: [1: [CGRect(x: 62, y: 30, width: 6, height: 10)]], style: .erase).data
                XCTAssertTrue(try program(clean).masks.isEmpty)
                let light = 0.30 * rgb[0] + 0.59 * rgb[1] + 0.11 * rgb[2]
                let chained = 0.12 * rgb[0] + 0.472 * rgb[1] + 0.022 * rgb[2]
                let partial = 0.2 * 0.502 + 0.3 * 0.52 + 0.3 * light
                let expected = kind == "Alpha" ? [1, 1, 1, 0.8, 0.6] : [0.502, light, chained, partial, 0.312]
                for (data, cut) in [(source, false), (clean, true)] {
                    let tile = try await PDFMetalDocument(data: data).render(page: 1, pixels: CGSize(width: 80, height: 60))
                    var row = [UInt8](repeating: 0, count: 320)
                    tile.texture.getBytes(&row, bytesPerRow: 320, from: MTLRegionMake2D(0, 35, 80, 1), mipmapLevel: 0)
                    for (i, value) in (expected + [cut ? 0 : expected[4]]).enumerated() {
                        XCTAssertEqual(Double(row[4 * (7 + i * 10)]), (1 - value) * 255, accuracy: 2,
                                       "\(kind) \(mode) field \(i) cut \(cut)")
                    }
                }
                if kind == "Luminosity", let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("mask-blend-\(mode).pdf"))
                }
            }
        }
    }

    @MainActor func testAdvancedPDFBlendModesAndNativeExport() async throws {
        let modes = blendSamples
        func check(_ data: Data, _ rgb: [Double], _ label: String) async throws {
            let tile = try await PDFMetalDocument(data: data).render(page: 1, pixels: CGSize(width: 80, height: 60))
            var bgra = [UInt8](repeating: 0, count: 4)
            tile.texture.getBytes(&bgra, bytesPerRow: 4, from: MTLRegionMake2D(22, 35, 1, 1), mipmapLevel: 0)
            for c in 0..<3 { XCTAssertEqual(Double(bgra[2 - c]), (rgb[c] * 255).rounded(), accuracy: 1, label) }
            XCTAssertEqual(bgra[3], 255)
        }
        let background = ".2 .6 .8 rg 8 10 80 60 re f q /Half gs "
        let foreground = ".8 .4 .4 rg 18 25 30 20 re f Q"
        for (mode, rgb) in modes {
            let data = transparencyPage(background + foreground, state: "/BM /\(mode)")
            try await check(data, rgb, mode)
            let group = transparencyPage(background + "1 0 0 1 18 25 cm /Layer Do Q",
                state: "/BM [/Vendor /\(mode) /Normal] /ca .6",
                form: ".8 .4 .4 rg 0 0 20 20 re f 10 0 20 20 re f")
            let partial = zip(rgb, [0.2, 0.6, 0.8]).map { $0 * 0.6 + $1 * 0.4 }
            try await check(group, partial, mode + " group")
            let redacted = try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 18, y: 25, width: 4, height: 6)]], style: .blackout, resolution: .native)
            try await check(redacted.data, rgb, mode + " reopened")
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try redacted.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("blend-\(mode).pdf"))
            }
        }
        for value in ["[]", "[/Vendor]", "[1 /Normal]", "[/HardLight 1]"] {
            XCTAssertThrowsError(try program(transparencyPage("/Half gs", state: "/BM \(value)")))
        }
    }

    @MainActor func testNestedTransparencyResetsAlphaAndRestoresBackdrop() async throws {
        func form(_ content: String) -> String {
            """
            << /Type /XObject /Subtype /Form /BBox [0 0 30 20] /Length \(content.utf8.count)
            /Group << /S /Transparency /I true /CS /DeviceRGB >> >>
            stream
            \(content)
            endstream
            """
        }
        let resources = """
            /Resources << /ExtGState << /Half << /ca .5 >> >>
            /XObject << /Outer 10 0 R /Inner 11 0 R >> >>
            """
        let data = fixture("q /Half gs 1 0 0 1 18 25 cm /Outer Do Q 0 0 0 rg 58 25 10 20 re f",
            annotation: resources, extraObjects: [
                form("q /Half gs /Inner Do Q 0 0 1 rg 20 0 10 20 re f"),
                form("1 0 0 rg 0 0 15 20 re f 5 0 15 20 re f")
            ])
        let tile = try await PDFMetalDocument(data: data).render(page: 1, pixels: CGSize(width: 80, height: 60))
        func pixel(_ x: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 4)
            tile.texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(x, 35, 1, 1), mipmapLevel: 0)
            return bytes
        }
        XCTAssertEqual(pixel(12), [191,191,255,255])
        XCTAssertEqual(pixel(22), pixel(12))
        XCTAssertEqual(pixel(35), [255,127,127,255])
        XCTAssertEqual(pixel(55), [0,0,0,255])
    }

    @MainActor func testKnockoutPageAndFormPreserveOpaquePaint() async throws {
        let content = """
            q 1 0 0 1 18 25 cm /Layer Do Q
            q 20 0 0 12 43 32 cm /Image Do Q
            q 1.2 0 0 .8 0 0 cm 0 1 0 RG 3 w 18 35 22 14 re S Q
            BT /F 10 Tf 18 54 Td (AB) Tj ET
            """
        let form = "1 0 0 rg 0 0 20 20 re f 0 0 1 rg 10 0 20 20 re f"
        let data = transparencyPage(content, pageGroup: "/K true", group: "/I true /K true", form: form)
        let control = transparencyPage(content, form: form)
        for width in [CGFloat(80), 240] {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: width)
            let expected = try await PDFMetalDocument(data: control).pageImage(page: 1, width: width)
            XCTAssertEqual(try XCTUnwrap(image.dataProvider?.data) as Data,
                           try XCTUnwrap(expected.dataProvider?.data) as Data)
        }
        let editor = try PDFEditingDocument(data: data)
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "BA")
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 240)
    }

    @MainActor func testUniformKnockoutOpacityPreservesEdgesAndText() async throws {
        let body = """
            1 0 0 rg 0 0 15 20 re f
            0 0 1 rg 5 0 m 5 12 15 17 20 20 c 20 0 l h f
            0 1 0 RG 2 w 2 5 m 26 18 l S
            BT /F 10 Tf 5 4 Td (AB) Tj ET
            """
        let prefix = "0 0 0 rg 8 10 80 60 re f q 1 0 0 1 18 25 cm "
        for isolated in ["true", "false"] {
            let data = transparencyPage(prefix + "/Layer Do Q", group: "/I \(isolated) /K true",
                                        state: "/ca .5 /CA .5", form: "/Half gs " + body)
            let reference = transparencyPage(prefix + "/Half gs /Layer Do Q", form: body)
            for width in [CGFloat(80), 237] {
                let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: width)
                let expected = try await PDFMetalDocument(data: reference).pageImage(page: 1, width: width)
                XCTAssertEqual(try XCTUnwrap(image.dataProvider?.data) as Data,
                               try XCTUnwrap(expected.dataProvider?.data) as Data)
            }
            XCTAssertEqual(try PDFReadingSnapshot(data: data).text(1).text, "AB")
        }
    }

    @MainActor func testMixedKnockoutOpacityRespectsClipsAndRedaction() async throws {
        let content = "0 0 1 rg 8 10 80 60 re f q 1 0 0 1 18 25 cm /Layer Do Q"
        let form = """
            1 0 0 rg 0 0 30 20 re f
            q 10 0 10 20 re W n /Half gs 0 1 0 rg 5 0 20 20 re 12 5 6 10 re f* Q
            """
        for alpha in ["0", ".5"] {
            let data = transparencyPage(content, group: "/I true /K true", state: "/ca \(alpha)", form: form)
            let model = """
                1 0 0 rg 0 0 10 20 re 20 0 10 20 re 12 5 6 10 re f
                /Half gs 0 1 0 rg 10 0 10 20 re 12 5 6 10 re f*
                """
            let reference = transparencyPage(content, state: "/ca \(alpha)", form: model)
            let expected = try await PDFMetalDocument(data: reference).pageImage(page: 1, width: 160)
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 160)
            XCTAssertEqual(try XCTUnwrap(image.dataProvider?.data) as Data,
                           try XCTUnwrap(expected.dataProvider?.data) as Data)
            let cut = try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 20, y: 28, width: 3, height: 4)]], style: .blackout, resolution: .native)
            let saved = try await PDFMetalDocument(data: cut.data).pageImage(page: 1, width: 160)
            let pixels = try XCTUnwrap(saved.dataProvider?.data) as Data
            let original = try XCTUnwrap(image.dataProvider?.data) as Data
            for x in [16, 21, 25, 35] {
                let i = 70 * saved.bytesPerRow + 2 * x * 4
                XCTAssertEqual(pixels[i..<(i + 4)], original[i..<(i + 4)])
            }
            let i = 80 * saved.bytesPerRow + 27 * 4
            XCTAssertEqual(Array(pixels[i..<(i + 3)]), [0, 0, 0])
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try cut.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("knockout-\(alpha)-redacted.pdf"))
            }
        }
    }

    @MainActor func testKnockoutStrokesKeepPenSpaceAndSeparateFillAlpha() async throws {
        let content = "0 0 1 rg 8 10 80 60 re f q 1 0 0 1 18 25 cm /Layer Do Q"
        let background = "1 0 0 rg 0 0 30 20 re f "
        let cases = [
            // The inner half of the black stroke must also knock out the green fill.
            (background + "/Half gs 0 1 0 rg 0 G 2 w 5 5 20 10 re B",
             """
             1 0 0 rg 0 0 30 20 re 4 4 22 12 re f*
             /Half gs 0 1 0 rg 6 6 18 8 re f 0 G 2 w 5 5 20 10 re S
             """),
            // Clip only the first dash. A twofold horizontal stretch affects
            // dash lengths but leaves the line's vertical thickness unchanged.
            (background + "q 2 0 28 20 re W n 2 0 0 1 0 0 cm /Half gs 0 G 2 w [3 2] 0 d 0 10 m 15 10 l S Q",
             """
             1 0 0 rg 0 0 30 20 re 2 9 4 2 re 10 9 6 2 re 20 9 6 2 re f*
             /Half gs 0 G 2 w 2 10 m 6 10 l 10 10 m 16 10 l 20 10 m 26 10 l S
             """),
            ("1 0 0 RG 6 w 0 10 m 30 10 l S /Half gs 0 1 0 rg 8 5 12 10 re f",
             "1 0 0 rg 0 7 8 6 re 20 7 10 6 re f /Half gs 0 1 0 rg 8 5 12 10 re f")
        ]
        for (index, pair) in cases.enumerated() {
            let source = transparencyPage(content, group: "/I true /K true", form: pair.0)
            let reference = transparencyPage(content, form: pair.1)
            for width in [CGFloat(80), 240] {
                let actual = try await PDFMetalDocument(data: source).pageImage(page: 1, width: width)
                let expected = try await PDFMetalDocument(data: reference).pageImage(page: 1, width: width)
                XCTAssertEqual(try XCTUnwrap(actual.dataProvider?.data) as Data,
                               try XCTUnwrap(expected.dataProvider?.data) as Data, "stroke \(index) width \(width)")
            }
            let copy = try PDFRedactedCopy(source: source, pageCount: 1,
                regions: [1: [CGRect(x: 20, y: 34, width: 2, height: 2)]], style: .blackout, resolution: .native)
            let reopened = try await PDFMetalDocument(data: copy.data).pageImage(page: 1, width: 80)
            let pixels = try XCTUnwrap(reopened.dataProvider?.data) as Data
            let i = 35 * reopened.bytesPerRow + 13 * 4
            XCTAssertEqual(Array(pixels[i..<(i + 3)]), [0, 0, 0])
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("knockout-stroke-\(index).pdf"))
            }
        }
    }

    @MainActor func testMixedKnockoutTextDoesNotLeaveRedactedSilhouettes() async throws {
        func sample(_ mode: Int, omit: Bool = false, cid: Bool = false) throws -> Data {
            let first = omit ? "" : (cid ? "<002B> Tj" : "(H) Tj")
            let next = cid ? "<002B>" : "(H)"
            let body = """
                0 g 8 10 80 60 re f
                /Half gs 1 0 0 rg 0 1 0 RG 1 w
                BT /T 24 Tf \(mode) Tr 1 0 0 1 16 26 Tm \(first) 1 0 0 1 50 26 Tm \(next) Tj ET
                """
            let fields = """
                /Group << /S /Transparency /K true /CS /DeviceRGB >>
                /Resources << /ExtGState << /Half << /ca .5 /CA .25 >> >> /Font << /T 10 0 R >> >>
                """
            let map = "2 beginbfchar <002B> <0048> <0031> <004E> endbfchar"
            let font = """
                << /Type /Font /Subtype /Type0 /BaseFont /ArialMT /Encoding /Identity-H /ToUnicode 11 0 R
                /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /ArialMT /DW 722
                /FontDescriptor << /FontFile2 7 0 R >> >>] >>
                """
            if cid {
                let file = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
                return fixture(body, annotation: fields, font: file, extraObjects: [
                    font, "<< /Length \(map.utf8.count) >>\nstream\n\(map)\nendstream"
                ])
            }
            return fixture(body, annotation: fields, extraObjects: [
                "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"
            ])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for cid in [false, true] {
            for mode in [0, 1, 2] {
                let original = try sample(mode, cid: cid)
                let color = try await pixels(original)
                // Translucent red/green reveals white paper, never the black rectangle.
                let dots = stride(from: 0, to: color.count, by: 4)
                if mode != 1 {
                    XCTAssertTrue(dots.contains { color[$0] == 127 && color[$0 + 1] == 127 && color[$0 + 2] == 255 })
                }
                if mode != 0 {
                    XCTAssertTrue(dots.contains { color[$0] == 191 && color[$0 + 1] == 255 && color[$0 + 2] == 191 })
                }
                let reader = try PDFReadingDocument(data: original)
                let hits = try await reader.find("H")
                XCTAssertEqual(hits.count, 2)
                func cut(_ data: Data) throws -> Data {
                    // A tiny intersection with the first H must remove the
                    // full shape, including its negative space in the backdrop.
                    try PDFRedactedCopy(source: data, pageCount: 1,
                        regions: [1: [CGRect(x: 18, y: 32, width: 1, height: 1)]], style: .blackout).data
                }
                let saved = try cut(original)
                let after = try await pixels(saved)
                let expected = try await pixels(cut(sample(mode, omit: true, cid: cid)))
                XCTAssertEqual(after, expected, "CID \(cid), Tr \(mode)")
                XCTAssertTrue(try program(saved).glyphs.isEmpty)
                if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("knockout-text-\(cid)-\(mode).pdf"))
                }
            }
        }
        let editor = try PDFEditingDocument(data: sample(0))
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "N")
        let edited = await editor.data
        let reopened = try PDFReadingDocument(data: edited)
        let hits = try await reopened.find("N")
        XCTAssertEqual(hits.count, 1)
        _ = try await pixels(edited)
    }

    @MainActor func testKnockoutSoftMaskUsesShapeEvenAtZeroOpacity() async throws {
        func pixels(_ data: Data, _ width: Int) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: CGFloat(width))
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func cut(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 24, y: 33, width: 2, height: 4)]], style: .blackout).data
        }
        for (kind, alpha) in [("Alpha", "1"), ("Luminosity", ".5")] {
            for angle in [0, 90] {
                func sample(knockout: Bool) -> Data {
                    let background = knockout ? "f" : "5 4 20 12 re f*"
                    let body = """
                        q 1 0 0 1 18 25 cm 1 0 0 rg 0 0 30 20 re \(background)
                        /Half gs 0 1 0 rg 5 4 20 12 re f Q
                        """
                    return transparencyPage(body, rotation: angle, pageGroup: "/K \(knockout) /CS /DeviceRGB",
                        state: "/ca \(alpha) /SMask << /S /\(kind) /G 10 0 R >>", form: "1 g 10 0 10 20 re f")
                }
                let original = sample(knockout: true), reference = sample(knockout: false)
                for width in angle == 0 ? [80, 240] : [60, 180] {
                    let actual = try await pixels(original, width)
                    let expected = try await pixels(reference, width)
                    XCTAssertEqual(actual, expected, "\(kind), \(angle), \(width)")
                    if width == 80 {
                        func rgb(_ x: Int) -> [UInt8] {
                            let i = (35 * width + x) * 4
                            return [actual[i + 2], actual[i + 1], actual[i]]
                        }
                        XCTAssertEqual(rgb(12), [255, 0, 0])
                        XCTAssertEqual(rgb(17), [255, 255, 255])
                        XCTAssertEqual(rgb(25), kind == "Alpha" ? [0, 255, 0] : [127, 255, 127])
                    }
                }
                let saved = try cut(original)
                let reopened = try await pixels(saved, 240)
                let control = try await pixels(cut(reference), 240)
                XCTAssertEqual(reopened, control, "\(kind), \(angle)")
                if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("knockout-mask-\(kind)-\(angle).pdf"))
                }
            }
        }
    }

    @MainActor func testKnockoutSubgroupKeepsInternalOverlapAndClips() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func cut(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 21, y: 34, width: 2, height: 3)]], style: .blackout).data
        }
        for isolated in [false, true] {
            for masked in [false, true] {
                func sample(_ knockout: Bool) -> Data {
                    let mask = masked ? "/SMask << /S /Alpha /G 11 0 R >>" : ""
                    let fields = """
                        /Group << /S /Transparency /K \(knockout) /CS /DeviceRGB >>
                        /Resources << /ExtGState << /Half << /ca .5 \(mask) >> /Inner << /ca .5 >> /Last << /ca .25 >> >>
                        /XObject << /Layer 10 0 R >> >>
                        """
                    func layer(_ ink: String, _ isolated: Bool) -> String {
                        """
                        << /Type /XObject /Subtype /Form /BBox [0 0 30 20] /Length \(ink.utf8.count)
                        /Group << /S /Transparency /I \(isolated) /CS /DeviceRGB >> >>
                        stream
                        \(ink)
                        endstream
                        """
                    }
                    // The reference cuts the backdrop once for both children,
                    // and removes a later sibling's stripe from both children.
                    let red = knockout ? "f" : "4 4 22 12 re f*"
                    let stripe = knockout ? "" : "0 0 30 20 re 14 4 2 12 re W* n"
                    let body = """
                        1 0 0 1 18 25 cm 1 0 0 rg 0 0 30 20 re \(red)
                        q \(stripe) /Half gs /Layer Do Q
                        /Last gs 0 g 14 4 2 12 re f
                        """
                    let ink = "4 4 22 12 re W n 0 0 1 rg 0 0 18 20 re f /Inner gs 0 1 0 rg 12 0 18 20 re f"
                    return fixture(body, annotation: fields, extraObjects: [
                        layer(ink, isolated), layer("1 g 10 0 10 20 re f", true)
                    ])
                }
                let original = sample(true), reference = sample(false)
                let actual = try await pixels(original), expected = try await pixels(reference)
                XCTAssertEqual(actual, expected, "isolated \(isolated), masked \(masked)")
                let saved = try cut(original)
                let reopened = try await pixels(saved), control = try await pixels(cut(reference))
                XCTAssertEqual(reopened, control)
                if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("subgroup-\(isolated)-\(masked).pdf"))
                }
            }
        }
    }

    @MainActor func testKnockoutSubgroupDoesNotHoistUniformChildOpacity() async throws {
        let ink = "/Half gs 1 0 0 rg 0 0 20 20 re f 0 1 0 rg 10 0 20 20 re f"
        for isolated in [false, true] {
            func pixels(_ knockout: Bool) async throws -> Data {
                let data = transparencyPage("1 0 0 1 18 25 cm /Layer Do", pageGroup: "/K \(knockout)",
                    group: "/I \(isolated)", state: "/ca .5", form: ink)
                let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
                return try XCTUnwrap(image.dataProvider?.data) as Data
            }
            let actual = try await pixels(true), expected = try await pixels(false)
            XCTAssertEqual(actual, expected)
        }
    }

    @MainActor func testKnockoutSubgroupRedactionRemovesGlyphBeforeUnion() async throws {
        func cut(_ omit: Bool, x: CGFloat) async throws -> Data {
            let body = "0 g 8 10 80 60 re f q 1 0 0 1 18 25 cm /Half gs /Layer Do Q"
            let first = omit ? "" : "(H) Tj"
            let ink = "1 g BT /F 16 Tf 1 0 0 1 1 3 Tm \(first) 1 0 0 1 16 3 Tm (H) Tj ET"
            let data = transparencyPage(body, pageGroup: "/K true", state: "/ca .5", form: ink)
            let saved = try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: x, y: 34, width: 1, height: 1)]], style: .blackout).data
            let image = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        // Redaction takes PDF user coordinates. The crop starts at x=8.
        // A cut outside both letters must preserve the first H.
        let untouched = try await cut(false, x: 13), omitted = try await cut(true, x: 13)
        XCTAssertNotEqual(untouched, omitted)
        let actual = try await cut(false, x: 21), expected = try await cut(true, x: 21)
        XCTAssertEqual(actual, expected)
    }

    @MainActor func testKnockoutImageShapeDistinguishesHardAndSoftMasks() async throws {
        let mask = """
            << /Type /XObject /Subtype /Image /Width 2 /Height 1 /ColorSpace /DeviceGray
            /BitsPerComponent 8 /Filter /ASCIIHexDecode /Length 5 >>
            stream
            0080>
            endstream
            """
        for kind in ["opaque", "key", "soft"] {
            for angle in [0, 90] {
                func pixels(_ knockout: Bool) async throws -> Data {
                    let left = kind == "key" ? 40 : 20
                    let red = knockout ? "f" : "\(left) 20 \(60 - left) 20 re f*"
                    let body = """
                        1 0 0 rg 10 12 60 48 re \(red)
                        q 20 20 40 20 re W n /A gs 40 0 0 30 20 15 cm /Im Do Q
                        """
                    let fields = kind == "key" ? "/Mask [0 0]" : kind == "soft" ? "/SMask 10 0 R" : ""
                    let data = fixture(body, rotation: angle, annotation: "/Group << /S /Transparency /K \(knockout) >>",
                                       mask: fields, extraObjects: [mask])
                    let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: angle == 0 ? 240 : 180)
                    return try XCTUnwrap(image.dataProvider?.data) as Data
                }
                let actual = try await pixels(true), expected = try await pixels(false)
                XCTAssertEqual(actual, expected, "\(kind) \(angle)")
            }
        }
    }

    @MainActor func testKnockoutImageRemovesHiddenSamplesOnNativeSave() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func source(_ knockout: Bool) -> Data {
            let clip = knockout ? "" : "40 20 20 20 re W n"
            let body = """
                q \(clip) 40 0 0 20 20 20 cm /Im Do Q
                /A gs 0 1 0 rg 20 20 20 20 re f
                """
            return fixture(body, annotation: "/Group << /S /Transparency /K \(knockout) >>", rgb: true)
        }
        let actual = try await pixels(source(true)), expected = try await pixels(source(false))
        XCTAssertEqual(actual, expected)
        for cut in [false, true] {
            let mark = CGRect(x: cut ? 45 : 70, y: 24, width: 2, height: 2)
            func save(_ knockout: Bool) throws -> Data {
                try PDFRedactedCopy(source: source(knockout), pageCount: 1,
                    regions: [1: [mark]], style: .blackout).data
            }
            let saved = try save(true)
            let image = try await pixels(saved), reference = try await pixels(save(false))
            XCTAssertEqual(image, reference)
            let images = try program(saved).resources.images.values
            XCTAssertFalse(images.contains { $0.bytes.contains(0x12) })
            XCTAssertEqual(images.contains { $0.bytes.contains(0xAB) }, !cut)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("knockout-image-\(cut).pdf"))
            }
        }
    }

    @MainActor func testClearKnockoutBlendUsesInitialBackdrop() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let background = "0 0 1 rg 10 12 60 48 re "
        let rect = "18 25 30 20 re "
        let expected = try await pixels(transparencyPage(background + rect + "f* /Half gs 1 0 0 rg " + rect + "f",
                                                         state: "/ca .5"))
        for mode in ["Multiply", "Screen", "Overlay", "Darken", "Lighten", "ColorDodge", "ColorBurn",
                     "HardLight", "SoftLight", "Difference", "Exclusion", "Hue", "Saturation", "Color", "Luminosity"] {
            for operation in ["1 0 0 rg " + rect + "f", "1 0 0 1 18 25 cm /Layer Do"] {
                let data = transparencyPage(background + "f /Half gs " + operation, pageGroup: "/K true",
                                            state: "/BM /\(mode) /ca .5", form: "1 0 0 rg 0 0 30 20 re f")
                let actual = try await pixels(data)
                XCTAssertEqual(actual, expected, "\(mode) \(operation)")
            }
        }
    }

    @MainActor func testClearKnockoutBlendPreservesChildBackdropAndNativeSave() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func cut(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 33, y: 31, width: 2, height: 3)]], style: .blackout).data
        }
        let prefix = "1 0 0 1 18 25 cm 0 1 0 rg -4 -4 38 28 re "
        let ink = "0 0 1 rg 0 0 20 20 re f /Half gs 1 0 0 rg 10 0 20 20 re f"
        let state = "/BM /Multiply /ca .5"
        let reference = transparencyPage(prefix + "0 0 30 20 re f* /Layer Do", state: state, form: ink)
        let expected = try await pixels(reference), savedReference = try await pixels(cut(reference))
        for isolated in [true, false] {
            let data = transparencyPage(prefix + "f /Layer Do", pageGroup: "/K true",
                                        group: "/I \(isolated)", state: state, form: ink)
            let actual = try await pixels(data)
            XCTAssertEqual(actual, expected)
            let saved = try cut(data)
            let reopened = try await pixels(saved)
            XCTAssertEqual(reopened, savedReference)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("knockout-blend-\(isolated).pdf"))
            }
        }
    }

    @MainActor func testExternalKnockoutBackdropUsesOriginalColorAndOpacity() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func cut(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 32, y: 31, width: 2, height: 3)]], style: .blackout).data
        }
        for mode in ["Multiply", "Screen", "Difference"] {
            for alpha in ["1", ".5"] {
                func sample(_ knockout: Bool) -> Data {
                    let fields = """
                        /Resources << /ExtGState << /Outer << /ca \(alpha) >>
                        /Mix << /BM /\(mode) /ca \(knockout || alpha == "1" ? ".5" : ".25") >> >>
                        /XObject << /Layer 10 0 R /Image 8 0 R >> >>
                        """
                    let first = mode == "Difference" ? "20 0 0 20 0 0 cm /Image Do" : "0 1 0 rg 0 0 20 20 re f"
                    let ink = """
                        q \(first) Q
                        q 10 0 20 20 re W n /Mix gs 1 0 0 rg 0 0 30 20 re f Q
                        """
                    let layer = """
                        << /Type /XObject /Subtype /Form /BBox [0 0 30 20] /Length \(ink.utf8.count)
                        /Group << /S /Transparency /K true /I false /CS /DeviceRGB >> >>
                        stream
                        \(ink)
                        endstream
                        """
                    let front = knockout ? "/Outer gs /Layer Do" :
                        "q /Outer gs 0 0 10 20 re W n \(first) Q /Mix gs 1 0 0 rg 10 0 20 20 re f"
                    let background = "0 0 1 rg 8 10 80 60 re f 1 0 0 1 18 25 cm "
                    return fixture(background + front, annotation: fields, extraObjects: [layer])
                }
                let original = sample(true), reference = sample(false)
                let actual = try await pixels(original), expected = try await pixels(reference)
                XCTAssertEqual(actual, expected, "\(mode) \(alpha)")
                let saved = try cut(original)
                let reopened = try await pixels(saved), control = try await pixels(cut(reference))
                XCTAssertEqual(reopened, control, "\(mode) \(alpha)")
                if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("external-\(mode)-\(alpha).pdf"))
                }
            }
        }
    }

    @MainActor func testExternalKnockoutGroupMaskSurvivesChildReset() async throws {
        func layer(_ ink: String, _ flags: String) -> String {
            """
            << /Type /XObject /Subtype /Form /BBox [0 0 30 20] /Length \(ink.utf8.count)
            /Group << /S /Transparency /CS /DeviceRGB \(flags) >> >>
            stream
            \(ink)
            endstream
            """
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func cut(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 32, y: 31, width: 2, height: 3)]], style: .blackout).data
        }
        for kind in ["Alpha", "Luminosity"] {
            for nested in [false, true] {
                func sample(_ knockout: Bool) -> Data {
                    let mask = "<< /S /\(kind) /G 11 0 R >>"
                    let fields = """
                        /Resources << /ExtGState << /Outer << /SMask \(mask) /ca .5 >>
                        /Mix << /BM /Multiply /ca \(knockout ? ".5" : ".25") /SMask \(knockout ? "/None" : mask) >> >>
                        /XObject << /Layer 10 0 R /Child 12 0 R >> >>
                        """
                    let red = "1 0 0 rg 10 0 20 20 re f"
                    let top = "/Mix gs " + (nested ? "/Child Do" : red)
                    let ink = "0 1 0 rg 0 0 20 20 re f " + top
                    let foreground = knockout ? "/Outer gs /Layer Do" : "q /Outer gs 0 1 0 rg 0 0 10 20 re f Q " + top
                    let body = "0 0 1 rg 8 10 80 60 re f 1 0 0 1 18 25 cm " + foreground
                    let gray = kind == "Alpha" ? "1" : ".5"
                    return fixture(body, annotation: fields, extraObjects: [
                        layer(ink, "/I false /K true"), layer("\(gray) g 5 0 20 20 re f", "/I true"),
                        layer(red, "/I true")
                    ])
                }
                let data = sample(true), reference = sample(false)
                let actual = try await pixels(data), expected = try await pixels(reference)
                XCTAssertEqual(actual, expected, "\(kind), nested \(nested)")
                let saved = try cut(data)
                let reopened = try await pixels(saved), control = try await pixels(cut(reference))
                XCTAssertEqual(reopened, control, "\(kind), nested \(nested)")
                if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("external-mask-\(kind)-\(nested).pdf"))
                }
            }
        }
    }

    @MainActor func testKnockoutInterpolatedMaskPreservesFractionalCoverage() async throws {
        func pixels(_ data: Data, _ width: CGFloat) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: width)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        func cut(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 66, y: 17, width: 2, height: 3)]], style: .blackout).data
        }
        for kind in ["key", "mask", "stencil"] {
            for alpha in ["1", ".5"] {
                func sample(_ knockout: Bool, angle: Int) -> Data {
                    let fields = """
                        /Resources << /ExtGState << /Half << /ca \(alpha) >> >>
                        /XObject << /Layer 10 0 R /Image 8 0 R /Stencil 11 0 R >> >>
                        """
                    let child = kind == "stencil" ? "1 g /Stencil Do" : "/Image Do"
                    let ink = """
                        \(knockout ? "/Half gs" : "") 1 0 0 rg 0 0 40 20 re f
                        40 0 0 20 0 0 cm \(child)
                        """
                    let layer = """
                        << /Type /XObject /Subtype /Form /BBox [0 0 40 20] /Length \(ink.utf8.count)
                        /Group << /S /Transparency /K \(knockout) /I true /CS /DeviceRGB >> >>
                        stream
                        \(ink)
                        endstream
                        """
                    let stencil = """
                        << /Type /XObject /Subtype /Image /ImageMask true /Width 2 /Height 1 /Interpolate true
                        /Filter /ASCIIHexDecode /Length 3 >>
                        stream
                        80>
                        endstream
                        """
                    let mask = kind == "key" ? "/Mask [0 0]" : "/Mask 11 0 R"
                    let body = "0 g 8 10 80 60 re f 1 0 0 1 18 25 cm \(knockout ? "" : "/Half gs") /Layer Do"
                    return fixture(body, rotation: angle, annotation: fields, mask: mask + " /Interpolate true",
                                   extraObjects: [layer, stencil])
                }
                for angle in [0, 90] {
                    let data = sample(true, angle: angle), reference = sample(false, angle: angle)
                    let width: CGFloat = angle == 0 ? 240 : 180
                    let actual = try await pixels(data, width), control = try await pixels(reference, width)
                    XCTAssertEqual(actual, control, "\(kind), \(alpha), \(angle)")
                    if angle == 0 {
                        let greens = (45..<135).map { actual[(105 * 240 + $0) * 4 + 1] }
                        XCTAssertGreaterThan(Set(greens).count, 30, kind)
                        let saved = try cut(data)
                        let reopened = try await pixels(saved, width), expected = try await pixels(cut(reference), width)
                        XCTAssertEqual(reopened, expected, "\(kind), \(alpha)")
                        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("hard-edge-\(kind)-\(alpha).pdf"))
                        }
                    }
                }
            }
        }
    }

    @MainActor func testKnockoutStencilSeparatesOpacityFromCoverage() async throws {
        func pixels(_ knockout: Bool, _ opacity: String) async throws -> Data {
            let fields = """
                /Group << /S /Transparency /K \(knockout) >>
                /Resources << /ExtGState << /Half << /ca \(opacity) >> >> >>
                """
            let red = knockout ? "f" : "40 20 20 20 re f*"
            let body = """
                1 0 0 rg 20 20 40 20 re \(red)
                /Half gs 0 0 1 rg 40 0 0 20 20 20 cm
                BI /W 2 /H 1 /IM true /F /AHx ID 80> EI
                """
            let image = try await PDFMetalDocument(data: fixture(body, annotation: fields)).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for alpha in ["0", ".5"] {
            let actual = try await pixels(true, alpha), expected = try await pixels(false, alpha)
            XCTAssertEqual(actual, expected, alpha)
        }
    }

    func testUnsupportedGroupFeaturesAreExplicit() throws {
        for group in ["/K 1", "/I 123", "/CS /Unknown"] {
            XCTAssertThrowsError(try program(transparencyPage("/Layer Do", group: group)), group)
        }
        for state in ["/ca .5 /LW 0", "/CA .5 /LW 0"] {
            let overlap = "0 0 20 20 re f /Half gs 1 0 0 rg 10 0 20 20 re B"
            XCTAssertThrowsError(try program(transparencyPage("/Layer Do", group: "/K true", state: state, form: overlap)))
        }
        XCTAssertThrowsError(try program(transparencyPage("0 0 30 30 re f /Half gs /Layer Do",
            group: "/K true /I false", state: "/BM /Multiply", form: "/Half gs 0 0 10 10 re f")))
        let masked = fixture("0 0 40 40 re f /A gs 20 0 0 20 10 15 cm /Im Do",
                             annotation: "/Group << /S /Transparency /K true >>", mask: "/Mask [0 0] /Interpolate true")
        XCTAssertThrowsError(try program(masked)) { error in
            XCTAssertTrue(String(describing: error).contains("knockout"), "\(error)")
        }
        for state in ["/BM /Unknown", "/SMask << /S /Alpha >>", "/TK false", "/AIS 1", "/TK /False", "/OP 1", "/op 0", "/OPM 2"] {
            XCTAssertThrowsError(try program(transparencyPage("/Half gs", state: state)), state)
        }
        XCTAssertThrowsError(try program(transparencyPage("/Layer Do", group: "/K true",
            state: "/AIS true /ca .5", form: "/Half gs 0 0 10 10 re f")))
        XCTAssertThrowsError(try program(transparencyPage("/Half gs /Layer Do", group: "/I false",
            state: "/ca .5 /BM /Multiply", form: "/Half gs 0 0 10 10 re f")))
    }

    @MainActor func testKnockoutDeviceStrokesUseFullPageGrid() async throws {
        func bytes(_ tile: PDFReplayTile) -> [UInt8] {
            let t = tile.texture
            var result = [UInt8](repeating: 0, count: t.width * t.height * 4)
            t.getBytes(&result, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
            return result
        }
        for angle in [0, 90] {
            for (adjust, pen, line) in [(true, "0", "40.19"), (true, ".85", "40.19"), (false, "0", "40.5")] {
                let body = "/Half gs 0 G \(pen) w 2 0 0 1 0 0 cm [3 2] 0 d 10 \(line) m 35 \(line) l S"
                let state = "/CA .5 /SA \(adjust)"
                let data = transparencyPage("1 0 0 rg 8 10 80 60 re f " + body, rotation: angle,
                                            pageGroup: "/K true", state: state)
                let control = transparencyPage(body, rotation: angle, state: state)
                let renderer = try PDFMetalDocument(data: data)
                let reference = try PDFMetalDocument(data: control)
                for factor in adjust ? [1, 2, 4] : [1, 3] {
                    let w = (angle == 0 ? 80 : 60) * factor
                    let h = (angle == 0 ? 60 : 80) * factor
                    let size = CGSize(width: w, height: h)
                    let full = bytes(try await renderer.render(page: 1, pixels: size))
                    let ordinary = bytes(try await reference.render(page: 1, pixels: size))
                    var samples = 0, mismatch = 0
                    for i in stride(from: 0, to: full.count, by: 4) {
                        if ordinary[i] == 255 {
                            if full[i] != 0 || full[i + 1] != 0 || full[i + 2] != 255 { mismatch += 1 }
                        } else {
                            samples += 1
                            if full[i] != 127 || full[i + 1] != 127 || full[i + 2] != 127 { mismatch += 1 }
                        }
                    }
                    let thickness = pen == "0" ? 1 : max(1, Int((0.85 * Double(factor)).rounded()))
                    XCTAssertEqual(samples, 30 * factor * thickness)
                    XCTAssertEqual(mismatch, 0, "\(angle) \(factor) \(pen) SA \(adjust)")
                    let region = CGRect(x: 7, y: 9, width: w - 16, height: h - 18)
                    let tile = bytes(try await renderer.render(page: 1, pixels: size, region: region))
                    let row = Int(region.width) * 4
                    for y in 0..<Int(region.height) {
                        let start = ((y + 9) * w + 7) * 4
                        XCTAssertEqual(Array(tile[(y * row)..<(y * row + row)]), Array(full[start..<(start + row)]))
                    }
                }
            }
        }
    }

    @MainActor func testStrokeAdjustmentOnAbsolutePixelGrid() async throws {
        func sample(_ body: String, rotation: Int = 0) -> Data {
            fixture(body, rotation: rotation, annotation: """
                /Resources << /ExtGState << /On << /SA true >> /Off << /SA false >> >> >>
                """)
        }
        func pixels(_ tile: PDFReplayTile) -> [UInt8] {
            let t = tile.texture
            var bytes = [UInt8](repeating: 0, count: t.width * t.height * 4)
            t.getBytes(&bytes, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
            return bytes
        }
        let body = ".85 w 20.21 15 m 20.21 35 l 20.21 60 l S 30 40.19 m 72 40.19 l S"
        let source = sample("/On gs " + body)
        let renderer = try PDFMetalDocument(data: source)
        for (scale, width) in [(1, 1), (2, 2), (4, 3)] {
            let w = 80 * scale, h = 60 * scale
            let size = CGSize(width: w, height: h)
            let full = pixels(try await renderer.render(page: 1, pixels: size))
            func check(_ row: [UInt8]) {
                XCTAssertEqual(row.filter { $0 == 0 }.count, width)
                XCTAssertTrue(row.allSatisfy { $0 == 0 || $0 == 255 })
            }
            for y in [17, 46] {
                check((0..<w).map { full[(y * scale * w + $0) * 4] })
            }
            check((0..<h).map { full[($0 * w + 40 * scale) * 4] })
            let region = CGRect(x: 7, y: 9, width: w - 16, height: h - 18)
            let tile = pixels(try await renderer.render(page: 1, pixels: size, region: region))
            let stride = Int(region.width) * 4
            for y in 0..<Int(region.height) {
                let offset = ((y + 9) * w + 7) * 4
                XCTAssertEqual(Array(tile[(y * stride)..<((y + 1) * stride)]), Array(full[offset..<(offset + stride)]))
            }
        }
        func image(_ bytes: Data) async throws -> Data {
            let page = try await PDFMetalDocument(data: bytes).pageImage(page: 1, width: 80)
            return try XCTUnwrap(page.dataProvider?.data) as Data
        }
        let adjusted = try await image(source)
        let original = try await image(sample(body))
        let restored = try await image(sample("q /On gs Q " + body))
        let reset = try await image(sample("/On gs /Off gs " + body))
        XCTAssertNotEqual(adjusted, original)
        XCTAssertEqual(restored, original)
        XCTAssertEqual(reset, original)
        let dashed = try await image(sample("/On gs 2 0 0 1 0 0 cm 0 w [3 2] 0 d 10 40.2 m 35 40.2 l S"))
        let expected = try await image(fixture("1 w [6 4] 0 d 20 40.5 m 70 40.5 l S"))
        XCTAssertEqual(dashed, expected)
        let box = try await image(sample("/On gs 2 0 0 1 0 0 cm .8 w 10.1 20.2 15 20 re S"))
        let reference = try await image(fixture("2 0 0 1 0 0 cm 1 w 10 20.5 15 20 re S"))
        XCTAssertEqual(box, reference)
        let semantic = try program(source)
        let baseline = try program(sample(body))
        XCTAssertEqual(semantic.commands.count, baseline.commands.count)
        for (a, b) in zip(semantic.commands, baseline.commands) {
            if case .path(let path, let paint) = a, case .path(let other, _) = b {
                XCTAssertEqual(path, other)
                XCTAssertEqual(paint.style?.width, 0.85)
            }
        }
        let copy = try PDFRedactedCopy(source: source, pageCount: 1,
            regions: [1: [CGRect(x: 72, y: 56, width: 4, height: 5)]], style: .erase)
        _ = try await image(copy.data)
    }

    @MainActor func testExtendedStrokeStateAndRestore() async throws {
        func sample(_ settings: String, _ content: String = "/Pen gs") -> Data {
            fixture(content, annotation: """
                /Resources << /ExtGState << /Pen << /Type /ExtGState \(settings) >> /Alpha << /CA .65 >> >> >>
                """)
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for width in [0, 3] {
            let settings = "/LW \(width) /LC 1 /LJ 2 /ML 4 /D [[4 2 1] 1.5] /RI /Perceptual /FL 2 /CA .65 /SA false"
            func content(_ pen: String) -> String {
                "q 1 .2 0 .8 0 0 cm \(pen) 14 25 m 35 57 l 58 27 l S Q 12 16 m 73 16 l S"
            }
            let direct = content("\(width) w 1 J 2 j 4 M [4 2 1] 1.5 d /Perceptual ri 2 i /Alpha gs")
            let data = sample(settings, content("/Pen gs"))
            let actual = try await pixels(data), reference = try await pixels(sample("", direct))
            XCTAssertEqual(actual, reference)
            XCTAssertGreaterThan(actual.filter { $0 < 180 }.count, 100)
            let copy = try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 70, y: 56, width: 4, height: 5)]], style: .erase)
            _ = try await pixels(copy.data)
        }
        for bad in ["/LW -1", "/LC 1.5", "/LJ 3", "/ML 0", "/D [[0 0] 0]", "/D [[1 -1] 0]",
                    "/D [1 0]", "/D [[]]", "/FL 101", "/RI 1", "/SA 1", "/Font [1 10]", "/Unknown 1"] {
            XCTAssertThrowsError(try program(sample(bad)), bad)
        }
    }

    @MainActor func testGraphicsStateDeviceDefaults() async throws {
        let font = try Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let invert = "<< /FunctionType 2 /Domain [0 1] /C0 [1] /C1 [0] /N 1 >>"
        let defaults = """
            /TR \(invert) /TR2 /Default /BG \(invert) /BG2 /Default
            /UCR \(invert) /UCR2 /Default /HT /Default /SM .01
            """
        func page(_ state: String, _ text: String) -> Data {
            fixture("""
                0 0 1 rg q /Reset gs 1 0 0 rg 16 45 48 12 re B Q
                BT /F 16 Tf 20 20 Td (\(text)) Tj ET
                """, annotation: """
                /Resources << /Font << /F 6 0 R >> /ExtGState <<
                    /Reset << /Type /ExtGState /ca .5 /LW 2 \(state) >> >> >>
                """, font: font)
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let expected = try await pixels(page("", "AB"))
        for state in [defaults, "/TR /Identity /SM 0", "/TR2 /Identity /SM 1",
                      "/TR [/Identity /Identity /Identity /Identity]",
                      "/TR2 [/Identity /Identity /Identity /Identity]"] {
            let actual = try await pixels(page(state, "AB"))
            XCTAssertEqual(actual, expected, state)
        }
        for bad in ["/TR \(invert)", "/TR2 \(invert)", "/BG \(invert)", "/UCR \(invert)",
                    "/TR /Default", "/TR [/Identity]", "/TR2 [/Identity /Identity /Identity \(invert)]",
                    "/HT /Unknown", "/SM -.1", "/SM 1.1", "/SM true", "/Unknown /Default"] {
            XCTAssertThrowsError(try program(fixture("/G gs",
                annotation: "/Resources << /ExtGState << /G << \(bad) >> >> >>")), bad)
        }
        XCTAssertThrowsError(try program(type3Sample("(A) Tj", first: "6 0 0 0 5 7 d1 /Reset gs 0 0 5 7 re f")))
        _ = try program(type3Sample("(A) Tj", first: "6 0 d0 /Reset gs 0 0 5 7 re f"))
        let editor = try PDFEditingDocument(data: page(defaults, "AB"))
        let runs = try await editor.bodyRuns(page: 1)
        try await editor.replaceBodyText([(XCTUnwrap(runs.first), "BA")])
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        func erase(_ data: Data) throws -> Data {
            try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 22, y: 47, width: 10, height: 6)]], style: .erase).data
        }
        let clean = try erase(saved)
        let reference = page("", "BA")
        for (data, control) in [(saved, reference), (clean, try erase(reference))] {
            let actual = try await pixels(data)
            let expected = try await pixels(control)
            XCTAssertEqual(actual, expected)
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("defaults-edited.pdf"))
            try clean.write(to: URL(fileURLWithPath: dir).appendingPathComponent("defaults-clean.pdf"))
        }
    }

    func testPaintSpacesAndGraphicsState() throws {
        let page = try program(fixture("""
            /A gs /DeviceRGB cs /DeviceGray CS 1 0 0 scn 0.25 SCN
            q 0.1 g 0 0 1 RG Q
            12 12 10 10 re B
            0 1 0 sc 0.75 SC 22 22 10 10 re B
            0 0 0 1 k 32 32 10 10 re f
            """))
        var colors = [SIMD4<Double>]()
        for command in page.commands {
            guard case .path(_, let paint) = command else { continue }
            if case .solid(let fill) = paint.fill { colors.append(fill.components) }
            if case .solid(let stroke) = paint.stroke { colors.append(stroke.components) }
        }
        XCTAssertEqual(colors.count, 5)
        XCTAssertEqual(colors.prefix(4).map { $0 }, [
            SIMD4(1,0,0,0.5), SIMD4(0.25,0.25,0.25,1),
            SIMD4(0,1,0,0.5), SIMD4(0.75,0.75,0.75,1)
        ])
        XCTAssertThrowsError(try program(fixture("/DeviceRGB cs 0 sc")))
        XCTAssertThrowsError(try program(fixture("/Pattern cs /Unknown scn")))
    }

    private func textModeFixture(_ body: String, angle: Int = 0, knockout: Bool = false,
                                 hiddenLayer: Bool = false, marks: String = "") throws -> Data {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let font = try Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/PDFVariableCFF2.otf"))
        let group = knockout ? "/Group << /S /Transparency /K true /CS /DeviceRGB >>" : ""
        let alpha = knockout ? "/ExtGState << /Half << /ca .5 /CA .25 >> >>" : ""
        let properties = hiddenLayer ? "/Properties << /Hide 11 0 R >>" : ""
        let layers = hiddenLayer ? "/OCProperties << /OCGs [11 0 R] /D << /OFF [11 0 R] >> >>" : ""
        return fixture(body, rotation: angle,
            annotation: "\(marks) \(group) /Resources << \(properties) \(alpha) /Font << /T 10 0 R >> /XObject << /Im 8 0 R >> >>",
            font: font, openType: true, rgb: true, catalog: layers, extraObjects: ["""
            << /Type /Font /Subtype /Type1 /BaseFont /PDFTest-Regular /Encoding /WinAnsiEncoding
            /FirstChar 65 /LastChar 66 /Widths [600 600]
            /FontDescriptor << /Type /FontDescriptor /FontName /PDFTest-Regular /Flags 32
            /FontBBox [0 0 600 800] /ItalicAngle 0 /Ascent 800 /Descent -200
            /CapHeight 700 /StemV 80 /FontFile3 7 0 R >> >>
            """] + (hiddenLayer ? ["<< /Type /OCG /Name (Hidden) >>"] : []))
    }

    @MainActor func testHiddenTextClipStateAndPaint() async throws {
        let expected = try textModeFixture("13 50 8 6 re f 25 50 8 6 re f 65 22 5 5 re f")
        let control = try await ViewerRevision.load(PDFEditingDocument(data: expected))
        func pixels(_ image: CGImage) throws -> Data { try XCTUnwrap(image.dataProvider?.data) as Data }
        for mode in 4...7 {
            let source = try textModeFixture("""
                q 1 0 0 rg 0 0 1 RG 4 w BT /T 20 Tf \(mode) Tr 12 42 Td
                /OC /Hide BDC /Span << /ActualText (Secret) >> BDC (B) Tj EMC EMC 7 Tr (B) Tj ET
                0 g 8 50 50 10 re f Q 0 g 65 22 5 5 re f
                """, hiddenLayer: true)
            let scene = try program(source)
            XCTAssertEqual(scene.glyphs.map(\.code), [66])
            XCTAssertEqual(scene.glyphs.first?.transform.tx ?? 0, 16, accuracy: 1e-8)
            let clips = try XCTUnwrap(scene.textClips.values.first)
            XCTAssertEqual(clips.count, 2)
            XCTAssertNil(clips.first?.pen)
            let text = try PDFReadingSnapshot(data: source).text(1)
            XCTAssertEqual(text.text, "B")
            let revision = try await ViewerRevision.load(PDFEditingDocument(data: source))
            for backend in [PDFReferenceBackend.quartz, .mvg] {
                let actual = try await revision.image(1, width: 320, backend: backend)
                let reference = try await control.image(1, width: 320, backend: backend)
                XCTAssertEqual(try pixels(actual), try pixels(reference), "\(mode) \(backend)")
            }
        }
    }

    @MainActor func testHiddenTextClipEditingAndRedaction() async throws {
        let marks = "/Annots [<< /Subtype /Square /Rect [62 16 74 28] /C [0 0 0] /IC [0 0 0] /F 4 >>]"
        let source = try textModeFixture("""
            q BT /T 20 Tf 7 Tr 12 42 Td /OC /Hide BDC (B) Tj EMC ET
            0 g 8 10 80 60 re f Q BT /T 12 Tf 0 Tr 38 30 Td (AB) Tj ET
            """, hiddenLayer: true, marks: marks)
        let scene = try program(source)
        let index = try XCTUnwrap(scene.textClips.keys.first)
        guard case .clip = scene.commands[index] else { return XCTFail("annotation displaced the text clip") }
        let editor = try PDFEditingDocument(data: source)
        let runs = try await editor.bodyRuns(page: 1)
        XCTAssertEqual(runs.map(\.text), ["AB"])
        let objects = try await editor.pageObjects(page: 1)
        XCTAssertEqual(objects.count, 1)
        try await editor.correct(XCTUnwrap(runs.first), text: "BA")
        let saved = await editor.data
        XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
        let cut = CGRect(x: 14, y: 46, width: 1, height: 1)
        let clean = try PDFRedactedCopy(source: saved, pageCount: 1, regions: [1: [cut]], style: .erase)
        let reference = try textModeFixture("BT /T 12 Tf 0 Tr 38 30 Td (BA) Tj ET", marks: marks)
        let control = try PDFRedactedCopy(source: reference, pageCount: 1, regions: [1: [cut]], style: .erase)
        let actual = try await PDFMetalDocument(data: clean.data).pageImage(page: 1, width: 320)
        let expected = try await PDFMetalDocument(data: control.data).pageImage(page: 1, width: 320)
        XCTAssertEqual(try XCTUnwrap(actual.dataProvider?.data) as Data, try XCTUnwrap(expected.dataProvider?.data) as Data)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try clean.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("hidden-clip-erased.pdf"))
            try vectorPrintSource(saved).write(to: URL(fileURLWithPath: dir).appendingPathComponent("hidden-clip-print.pdf"))
        }
    }

    @MainActor func testHiddenSpaceInstallsEmptyTextClip() async throws {
        let source = layered("BT /F 20 Tf 7 Tr 12 42 Td /OC /Hide BDC ( ) Tj EMC ET 0 g 8 10 80 60 re f")
        let image = try await PDFMetalDocument(data: source).pageImage(page: 1, width: 160)
        XCTAssertTrue((try XCTUnwrap(image.dataProvider?.data) as Data).allSatisfy { $0 == 255 })
        XCTAssertTrue(try program(source).glyphs.isEmpty)
        XCTAssertTrue(try PDFReadingSnapshot(data: source).text(1).text.isEmpty)
    }

    @MainActor func testTextRenderModesAndAccumulatedClips() async throws {
        for mode in 0...7 {
            // B is an eight-point rectangle. Its outline spans x=13...21 and y=42...56.
            let source = try textModeFixture("""
                q 1 0 0 rg 0 0 1 RG 2 w BT /T 20 Tf \(mode) Tr 12 42 Td (B) Tj [(B)] TJ ET
                0 1 0 rg 8 50 50 10 re f Q 0 g 66 40 4 10 re f
                """)
            let page = try program(source)
            XCTAssertEqual(page.glyphs.count, 2)
            XCTAssertEqual(page.commands.filter { if case .clip = $0 { return true }; return false }.count, mode >= 4 ? 1 : 0)
            let tile = try await PDFMetalDocument(data: source).render(page: 1, pixels: CGSize(width: 320, height: 240))
            func pixel(_ x: Int, _ y: Int) -> [UInt8] {
                var bytes = [UInt8](repeating: 0, count: 4)
                tile.texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D((x - 8) * 4, (70 - y) * 4, 1, 1), mipmapLevel: 0)
                return bytes
            }
            let white: [UInt8] = [255, 255, 255, 255], green: [UInt8] = [0, 255, 0, 255]
            for x in [17, 29] {
                XCTAssertEqual(pixel(x, 46), [0, 2, 4, 6].contains(mode) ? [0, 0, 255, 255] : white, "fill \(mode)")
                XCTAssertEqual(pixel(x - 4, 46), [1, 2, 5, 6].contains(mode) ? [255, 0, 0, 255] :
                    ([0, 4].contains(mode) ? [0, 0, 255, 255] : white), "stroke \(mode)")
                XCTAssertEqual(pixel(x, 53), green, "combined clip \(mode)")
            }
            XCTAssertEqual(pixel(40, 53), mode >= 4 ? white : green, "outside \(mode)")
            XCTAssertEqual(pixel(68, 45), [0, 0, 0, 255])
        }
        let space = fixture("BT /F 20 Tf 7 Tr 12 42 Td ( ) Tj ET 0 g 8 10 80 60 re f", baseFont: "Helvetica")
        let image = try await PDFMetalDocument(data: space).pageImage(page: 1, width: 160)
        XCTAssertTrue((try XCTUnwrap(image.dataProvider?.data) as Data).allSatisfy { $0 == 255 })
    }

    @MainActor func testTextRenderModeEditingAndStrokeRedaction() async throws {
        for mode in [1, 2, 4, 5, 6, 7] {
            let source = fixture("q 1 w BT /F 18 Tf \(mode) Tr 15 38 Td (AB) Tj ET 1 0 0 rg 8 10 80 60 re f Q",
                                 rotation: 90, baseFont: "Helvetica")
            let reader = try PDFReadingDocument(data: source)
            let hits = try await reader.find("AB")
            XCTAssertEqual(hits.count, 1, "mode \(mode)")
            let editor = try PDFEditingDocument(data: source)
            let runs = try await editor.bodyRuns(page: 1)
            try await editor.correct(XCTUnwrap(runs.first), text: "BA")
            let saved = await editor.data
            XCTAssertEqual(try PDFReadingSnapshot(data: saved).text(1).text, "BA")
            _ = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 240)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("text-mode-\(mode).pdf"))
            }
        }
        for mode in [1, 2] {
            let data = try textModeFixture("2 w BT /T 20 Tf \(mode) Tr 12 42 Td (BB) Tj ET")
            // Only the outer stroke of the first glyph overlaps this mark.
            let redacted = try PDFRedactedCopy(source: data, pageCount: 1,
                regions: [1: [CGRect(x: 12.2, y: 47, width: 0.3, height: 1)]], style: .blackout, resolution: .native)
            let page = try program(redacted.data)
            XCTAssertTrue(page.glyphs.isEmpty)
            XCTAssertTrue(page.resources.images.isEmpty)
            let tile = try await PDFMetalDocument(data: redacted.data).render(page: 1, pixels: CGSize(width: 320, height: 240))
            for (x, expected) in [(20, UInt8(255)), (68, UInt8(0))] {
                var bytes = [UInt8](repeating: 0, count: 4)
                tile.texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(x, 90, 1, 1), mipmapLevel: 0)
                XCTAssertEqual(bytes[0], expected)
            }
        }
    }

    @MainActor func testCutHairlinesKeepDashPhaseAndRemoveSourceSegments() async throws {
        let source = fixture("""
            q 18 20 44 35 re W n 2 0 0 1 0 0 cm 0 w
            8 30 m 32 30 l S [4 3] 0 d 8 45 m 32 45 l S Q
            """)
        let marks = [CGRect(x: 30, y: 25, width: 5, height: 25),
                     CGRect(x: 46, y: 25, width: 3, height: 25),
                     CGRect(x: 48, y: 25, width: 2, height: 25)]
        for style in [PDFRedactedCopy.Style.erase, .blackout] {
            let copy = try PDFRedactedCopy(source: source, pageCount: 1, regions: [1: marks], style: style)
            let rebuilt = try program(copy.data)
            XCTAssertTrue(rebuilt.resources.images.isEmpty)
            var strokes = 0
            for item in rebuilt.commands {
                let (command, space) = item.drawing
                guard let space, space.hairline, case .path(let elements, let paint) = command else { continue }
                strokes += 1
                // Three solid spans and five visible dashes. No subdivision
                // vertices should remain along any of these straight lines.
                XCTAssertEqual(elements.count, strokes == 1 ? 6 : 10)
                XCTAssertTrue(try XCTUnwrap(paint.style).dash.isEmpty)
                var previous: Double?
                for element in elements {
                    let x: Double
                    switch element {
                    case .move(let point): previous = nil; x = point.x + 8
                    case .line(let point): x = point.x + 8
                    default: return XCTFail("Unexpected retained hairline geometry")
                    }
                    XCTAssertTrue((17.999...62.001).contains(x))
                    for cut in marks {
                        XCTAssertTrue(max(previous ?? x, x) <= cut.minX || min(previous ?? x, x) >= cut.maxX)
                    }
                    previous = x
                }
            }
            XCTAssertEqual(strokes, 2)
            let document = try PDFMetalDocument(data: copy.data)
            for scale in [1, 2, 4] {
                let tile = try await document.render(page: 1, pixels: CGSize(width: 80 * scale, height: 60 * scale))
                func coverage(_ x: Int, _ y: Int) -> Double {
                    var pixels = [UInt8](repeating: 0, count: 16)
                    tile.texture.getBytes(&pixels, bytesPerRow: 4,
                        from: MTLRegionMake2D((x - 8) * scale, (70 - y) * scale - 2, 1, 4), mipmapLevel: 0)
                    return stride(from: 0, to: pixels.count, by: 4).reduce(0.0) { $0 + Double(255 - pixels[$1]) / 255 }
                }
                for x in [20, 36, 44, 51, 60] {
                    XCTAssertEqual(coverage(x, 30), 1, accuracy: 0.01)
                    XCTAssertEqual(coverage(x, 45), 1, accuracy: 0.01)
                }
                for x in [26, 40, 55] { XCTAssertEqual(coverage(x, 45), 0) }
                for x in [16, 63] { XCTAssertEqual(coverage(x, 30), 0) }
                for x in [32, 47] { XCTAssertEqual(coverage(x, 30), style == .erase ? 0 : 4) }
            }
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let file = style == .erase ? "hairline-cut-erase.pdf" : "hairline-cut-black.pdf"
                try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
            }
        }
    }

    func testCutHairlineCurvesAndClosedPaths() throws {
        let source = fixture("0 w 12 34 m 28 59 55 19 80 40 c S 14 20 64 38 re S")
        let copy = try PDFRedactedCopy(source: source, pageCount: 1,
            regions: [1: [CGRect(x: 34, y: 11, width: 12, height: 58)]], style: .erase)
        let page = try program(copy.data)
        var curves = 0, lines = 0
        for item in page.commands {
            let (command, space) = item.drawing
            guard space?.hairline == true, case .path(let elements, _) = command else { continue }
            var left = false
            for element in elements {
                let xs: [Double]
                switch element {
                case .move(let p): left = p.x <= 26; xs = [p.x]
                case .line(let p): lines += 1; xs = [p.x]
                case .cubic(let a, let b, let p): curves += 1; xs = [a.x, b.x, p.x]
                case .quad(let a, let p): curves += 1; xs = [a.x, p.x]
                case .close: continue
                }
                XCTAssertTrue(xs.allSatisfy { left ? $0 <= 26 : $0 >= 38 })
            }
        }
        XCTAssertGreaterThan(curves, 1)
        XCTAssertGreaterThan(lines, 3)
    }

    @MainActor func testPDFPenHairlinesAndDashes() async throws {
        let data = fixture("q 2 0 0 1 0 0 cm 0 w 8 30 m 32 30 l S [4 3] 0 d 8 45 m 32 45 l S Q")
        let copy = try PDFRedactedCopy(source: data, pageCount: 1,
            regions: [1: [CGRect(x: 72, y: 58, width: 5, height: 5)]], style: .blackout, resolution: .native)
        for source in [data, copy.data] {
            let document = try PDFMetalDocument(data: source)
            for scale in [1, 2, 4] {
                let tile = try await document.render(page: 1, pixels: CGSize(width: 80 * scale, height: 60 * scale))
                func coverage(_ x: Int, _ y: Int) -> Double {
                    var pixels = [UInt8](repeating: 0, count: 4 * 10)
                    tile.texture.getBytes(&pixels, bytesPerRow: 4,
                        from: MTLRegionMake2D((x - 8) * scale, (70 - y) * scale - 5, 1, 10), mipmapLevel: 0)
                    return stride(from: 0, to: pixels.count, by: 4).reduce(0.0) { $0 + Double(255 - pixels[$1]) / 255 }
                }
                XCTAssertEqual(coverage(20, 30), 1, accuracy: 0.01, "solid at \(scale)x")
                XCTAssertEqual(coverage(20, 45), 1, accuracy: 0.01, "dash at \(scale)x")
                XCTAssertEqual(coverage(26, 45), 0)
                XCTAssertEqual(coverage(32, 45), 1, accuracy: 0.01)
            }
        }
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("hairline-redacted.pdf"))
        }
    }

    @MainActor func testPDFPenAffinePathsAndText() async throws {
        func image(_ data: Data) async throws -> Data {
            let bitmap = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320)
            return try XCTUnwrap(bitmap.dataProvider?.data) as Data
        }
        for angle in [0, 90, 180, 270] {
            let source = fixture("2 0 0 1 0 0 cm 2 w 10 20 m 10 50 l S 14 30 m 35 30 l S", rotation: angle)
            let expected = fixture("18 20 4 30 re f 28 29 42 2 re f", rotation: angle)
            let actual = try await image(source)
            let reference = try await image(expected)
            XCTAssertEqual(actual, reference, "angle \(angle)")
        }
        let skewed = fixture("1 0 .5 1 0 0 cm 2 w 10 20 m 10 50 l S")
        let skewedImage = try await image(skewed)
        let reference = try await image(fixture("19 20 m 21 20 l 36 50 l 34 50 l h f"))
        XCTAssertEqual(skewedImage, reference)
        let data = try textModeFixture("2 0 0 1 0 0 cm 2 w BT /T 20 Tf 1 Tr 12 42 Td (BB) Tj ET")
        let tile = try await PDFMetalDocument(data: data).render(page: 1, pixels: CGSize(width: 320, height: 240))
        func black(_ x: Int, _ y: Int) -> Bool {
            var bytes = [UInt8](repeating: 0, count: 4)
            tile.texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            return bytes[0] == 0
        }
        XCTAssertEqual((55...90).filter { black($0, 80) }.count, 16)
        XCTAssertEqual((40...75).filter { black(100, $0) }.count, 8)
        let copy = try PDFRedactedCopy(source: data, pageCount: 1,
            regions: [1: [CGRect(x: 24.2, y: 47, width: 0.3, height: 1)]], style: .blackout, resolution: .native)
        let rebuilt = try program(copy.data)
        XCTAssertTrue(rebuilt.glyphs.isEmpty)
        XCTAssertTrue(rebuilt.resources.images.isEmpty)
        let output = try await image(copy.data)
        let expected = try await image(try textModeFixture(
            "2 0 0 1 0 0 cm 2 w BT /T 20 Tf 1 Tr 24 42 Td (B) Tj ET 12.095 46.99 .16 1.02 re f"))
        XCTAssertEqual(output, expected)
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("affine-stroke-redacted.pdf"))
        }
    }

    func testStrictRejection() {
        for content in [
            "Q", "q", "BT", "1 2 m 0 0 0 0 0 0 cm", "-1 w 0 0 m 1 1 l S", "1 2 3 rg", "0 Tr xx", "0 0 1 1 re f mystery",
            "/Fm Do", "BI", "<0", "[2", "/A gs 8 Tr", "-1 Tr", "2.5 Tr", String(repeating: "q ", count: 129),
        ] {
            XCTAssertThrowsError(try program(fixture(content, form: "/Fm Do")), content)
        }
    }

    func testTokenSlicesAndEscapedNames() throws {
        try Data("/#41B#43 /F#31 +.25 -3. T*".utf8).withUnsafeBytes { bytes in
            var lexer = Lexer(data: bytes)
            guard case .name("ABC") = try lexer.next(), case .name("F1") = try lexer.next(),
                case .value(0.25) = try lexer.next(), case .value(-3) = try lexer.next(),
                case .op("T*") = try lexer.next() else { return XCTFail() }
        }
        for input in ["/X#00", "/#F", "/#FF", String(repeating: "x", count: 257),
                      "/" + String(repeating: "#41", count: 257)] {
            try Data(input.utf8).withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                var lexer = Lexer(data: bytes)
                XCTAssertThrowsError(try lexer.next())
            }
        }
    }

    func testLexicalBoundaries() throws {
        try Data("% comment\n[(a\\053\\(b\\)) -45 <F>] TJ".utf8).withUnsafeBytes { bytes in
            var lexer = Lexer(data: bytes)
            guard case .array(let items) = try lexer.next(), case .bytes(let first) = items[0],
                case .bytes(let last) = items[2], case .op("TJ") = try lexer.next()
            else { return XCTFail() }
            XCTAssertEqual(first, Array("a+(b)".utf8))
            XCTAssertEqual(last, [240])
        }
        for n in 0...32 {
            var bad = CIDFont(data: Data(repeating: 1, count: n))
            XCTAssertThrowsError(try bad.unpack())
        }
    }

    @MainActor func testConcurrentDocumentStartupAndDirectOutput() async throws {
        PDFMetalDocument.prewarm()
        PDFMetalDocument.prewarm()
        try await PDFMetalDocument.waitForPrewarm()
        let red = try PDFMetalDocument(data: fixture("1 0 0 rg 8 10 80 60 re f"))
        let blue = try PDFMetalDocument(data: fixture("0 0 1 rg 8 10 80 60 re f"))
        let size = CGSize(width: 80, height: 60)
        async let left = red.render(page: 1, pixels: size)
        async let right = blue.render(page: 1, pixels: size)
        let (a, b) = try await (left, right)
        XCTAssertFalse(a.texture === b.texture)
        XCTAssertTrue(a.texture.device === b.texture.device)
        func sample(_ tile: PDFReplayTile) -> [UInt8] {
            let t = tile.texture
            XCTAssertEqual(t.pixelFormat, .bgra8Unorm)
            XCTAssertTrue(t.usage.contains([.shaderRead, .shaderWrite]))
            var pixel = [UInt8](repeating: 0, count: 4)
            t.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(4, 3, 1, 1), mipmapLevel: 0)
            return pixel
        }
        XCTAssertEqual(sample(a), [0, 0, 255, 255])
        XCTAssertEqual(sample(b), [255, 0, 0, 255])
    }

    @MainActor func testTileAndFormIsolation() async throws {
        let pdf = fixture(
            "/Fm Do q 8 10 40 60 re W* n 1 0 0 rg 8 40 80 30 re f Q 0 0 1 rg 48 10 40 60 re f",
            form: "0 1 0 rg -10 -10 80 60 re f")
        let renderer = try PDFMetalDocument(data: pdf)
        let size = CGSize(width: 80, height: 60)
        func pixels(_ tile: PDFReplayTile) -> [UInt8] {
            let t = tile.texture
            var bytes = [UInt8](repeating: 0, count: t.width * t.height * 4)
            t.getBytes(&bytes, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0)
            return bytes
        }
        do {
            _ = try await renderer.render(page: 2, pixels: size)
            XCTFail("invalid page accepted")
        } catch is PDFUnsupported {}
        let whole = pixels(try await renderer.render(page: 1, pixels: size))
        func sample(_ x: Int, _ y: Int) -> [UInt8] {
            let i = 4 * (80 * y + x)
            return Array(whole[i..<(i + 4)])
        }
        XCTAssertEqual(sample(5, 5), [0, 0, 255, 255])
        XCTAssertEqual(sample(5, 55), [0, 255, 0, 255])
        XCTAssertEqual(sample(15, 55), [255, 255, 255, 255])
        XCTAssertEqual(sample(65, 5), [255, 0, 0, 255])
        let tile = pixels(
            try await renderer.render(page: 1, pixels: size, region: CGRect(x: 17, y: 13, width: 48, height: 35)))
        for y in 0..<35 {
            let i = 4 * ((y + 13) * 80 + 17)
            XCTAssertEqual(Array(tile[(y * 192)..<(y * 192 + 192)]), Array(whole[i..<(i + 192)]))
        }
    }
}

extension ProgramTests {
    @MainActor private func capturePrint(_ revision: ViewerRevision) async throws -> Data {
        let pages = try await revision.preparePrint()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try pages.write(to: url)
        return try Data(contentsOf: url)
    }

    @MainActor func testReadOnlyPreviewUsesMetalWithoutEditing() async throws {
        let bytes = fixture("0 g 20 20 20 20 re f",
                            annotation: "/Annots [<< /Subtype /Square /Rect [20 20 40 40] /F 2 >>]",
                            second: "0 g 20 20 20 20 re f")
        let snapshot = PDFViewerFileAccess.Snapshot(data: bytes, prefix: bytes.count, diskLength: bytes.count,
            readOnly: true, synchronize: { _ in 1 }, write: { _, _, _ in })
        XCTAssertNil(snapshot.synchronize)
        XCTAssertNil(snapshot.write)
        let viewer = try await ViewerRevision.open(URL(fileURLWithPath: "/unused"), snapshot: snapshot, password: nil)
        XCTAssertNil(viewer.editor)
        XCTAssertFalse(viewer.canEditPages)
        XCTAssertEqual(viewer.sourcePage(2), 2)
        let printed = try await capturePrint(viewer)
        XCTAssertNil(printed.range(of: Data("/Subtype /Image".utf8)))
        XCTAssertEqual(try PDFReadingDocument(data: printed).count, 2)
        let page = try await viewer.image(1, width: 240)
        let next = try await viewer.image(2, width: 240)
        XCTAssertEqual(page.width, 240)
        XCTAssertEqual(next.width, 240)
        let started = await viewer.renderer.startedMetal
        XCTAssertTrue(started)
        for number in [0, 3] {
            do {
                _ = try await viewer.image(number, width: 240)
                XCTFail("accepted invalid page")
            } catch is PDFUnsupported {}
        }
    }

    @MainActor func testNativeRedactionSamplePages() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let source = env["PDF_PRINT_SAMPLES"], let output = env["PDF_PRINT_OUTPUT"] else { return }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: source),
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "pdf" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let bytes = try Data(contentsOf: file)
            let editor = try PDFEditingDocument(data: bytes)
            let reader = try PDFReadingSnapshot(data: bytes)
            var page = 1
            while page < reader.count, try reader.text(page).text.count < 200 { page += 1 }
            let single = try await editor.exportPages([page], expected: editor.revision)
            let viewer = try await ViewerRevision.load(PDFEditingDocument(data: single))
            let text = try await viewer.reader.text(1)
            let fragment = try XCTUnwrap(text.fragment(0..<text.text.prefix(4).utf8.count))
            let result = try await viewer.redactedCopy([fragment], style: .blackout)
            let reopened = try XCTUnwrap(PDFDocument(data: result.data))
            XCTAssertEqual(reopened.page(at: 0)?.numberOfCharacters, 0)
            let scene = try program(result.data)
            XCTAssertGreaterThan(scene.commands.count, 100)
            _ = try await PDFMetalDocument(data: result.data).render(page: 1, pixels: CGSize(width: 640, height: 800))
            try result.data.write(to: URL(fileURLWithPath: output).appendingPathComponent("redacted-outlines-" + file.lastPathComponent))
            print("Verified native redaction on page", page, file.lastPathComponent)
        }
    }

    func testNativeRedactionRemovesCoveredOutlinesAndImageSamples() throws {
        for angle in [0, 90, 180, 270] {
            let mark = CGRect(x: 18, y: 20, width: 18, height: 30)
            func redact(_ text: String) throws -> PDFRedactedCopy {
                let data = fixture("""
                    0 1 0 rg 8 10 80 60 re f
                    q 40 0 0 20 18 20 cm /Im Do Q
                    0 g BT /F 10 Tf 21 30 Td (\(text)) Tj ET
                    BT /F 10 Tf 62 30 Td (B) Tj ET
                    """, rotation: angle, rgb: true, baseFont: "Helvetica")
                return try PDFRedactedCopy(source: data, pageCount: 1, regions: [1: [mark]],
                                           style: .blackout, resolution: .native)
            }
            let result = try redact("A")
            let scene = try program(result.data)
            XCTAssertTrue(scene.glyphs.isEmpty)
            XCTAssertEqual(scene.resources.images.count, 1)
            let image = try XCTUnwrap(scene.resources.images.values.first)
            XCTAssertEqual(image.width, 2)
            XCTAssertEqual(image.height, 1)
            XCTAssertEqual(Array(image.bytes.prefix(3)), [0, 0, 0])
            // Compare every output path with an otherwise identical document
            // where the sensitive glyph never existed.
            let reference = try program(redact("").data)
            let paths = [scene, reference].map { page in
                page.commands.map { command in
                    if case .path(let elements, _) = command { return elements }
                    return []
                }.filter { !$0.isEmpty }
            }
            XCTAssertEqual(paths[0], paths[1])
            XCTAssertTrue(paths[0].joined().contains {
                switch $0 {
                case .cubic, .quad: true
                default: false
                }
            })
            XCTAssertEqual(Array(image.bytes.suffix(4)), [171, 205, 239, 255])
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try result.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("native-\(angle).pdf"))
            }
        }
    }

    func testNativeRedactionClearsClippedImageData() throws {
        let data = fixture("q 8 10 20 20 re 28 30 m W n 40 0 0 20 8 10 cm /Im Do Q", rgb: true)
        let result = try PDFRedactedCopy(source: data, pageCount: 1,
            regions: [1: [CGRect(x: 55, y: 40, width: 5, height: 5)]], style: .erase, resolution: .native)
        let scene = try program(result.data)
        let image = try XCTUnwrap(scene.resources.images.values.first)
        XCTAssertEqual(image.bytes, [18, 52, 86, 255, 0, 0, 0, 0])
    }

    func testNativeRedactionPreservesDisjointClipRegions() throws {
        let data = fixture("q 8 10 20 20 re 48 10 20 20 re 68 30 m W n 8 10 60 20 re f Q")
        let result = try PDFRedactedCopy(source: data, pageCount: 1,
            regions: [1: [CGRect(x: 55, y: 40, width: 5, height: 5)]], style: .erase, resolution: .native)
        let scene = try program(result.data)
        let rectangles = scene.commands.filter {
            if case .path = $0 { return true }
            return false
        }
        XCTAssertEqual(rectangles.count, 3)
    }

    @MainActor func testMixedKnockoutTextClipsRemoveEntireGlyphBeforeSubtracting() async throws {
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for mode in 4...7 {
            for rotation in [0, 90, 180, 270] {
                func document(_ body: String) throws -> Data {
                    try textModeFixture("""
                        0 g 8 10 80 60 re f
                        q 10 40 50 18 re W n /Half gs 1 0 0 rg 0 1 0 RG 2 w
                        BT /T 20 Tf \(mode) Tr \(body) ET
                        0 0 1 rg 8 10 80 60 re f Q
                        """, angle: rotation, knockout: true)
                }
                let source = try document("12 42 Td (B) Tj [(A)] TJ")
                let info = try program(source)
                XCTAssertEqual(info.glyphs.count, 2)
                XCTAssertEqual(info.textClips.values.first?.count, 2)
                let before = try await pixels(source)
                XCTAssertTrue(before.contains(127))
                let hits = try await PDFReadingDocument(data: source).find("BA")
                XCTAssertEqual(hits.count, 1)
                // For Tr 5 and 6 hit only the stroke of B. A shares the ET clip.
                let mark = CGRect(x: mode == 5 || mode == 6 ? 12.2 : 14, y: 46, width: 0.3, height: 2)
                func cut(_ bytes: Data) throws -> Data {
                    try PDFRedactedCopy(source: bytes, pageCount: 1, regions: [1: [mark]], style: .blackout).data
                }
                let saved = try cut(source)
                let actual = try await pixels(saved)
                let expected = try await pixels(cut(document("24 42 Td (A) Tj")))
                XCTAssertEqual(actual, expected, "mode \(mode), rotation \(rotation)")
                XCTAssertNotEqual(actual, before)
                XCTAssertTrue(actual.contains(127))
                let single = try document("12 42 Td (B) Tj")
                let empty = try await pixels(cut(single))
                let paper = try textModeFixture("0 g 8 10 80 60 re f", angle: rotation, knockout: true)
                let blank = try await pixels(cut(paper))
                XCTAssertEqual(empty, blank, "empty clip, mode \(mode), rotation \(rotation)")
                // The writer expands the mask by 0.01 pt. Align its outer
                // edges to avoid antialiasing the cut and the patch separately.
                let aligned = CGRect(x: 14.01, y: 46.01, width: 0.98, height: 1.98)
                let clean = try PDFRedactedCopy(source: single, pageCount: 1, regions: [1: [aligned]], style: .blackout)
                let black = try await pixels(clean.data)
                XCTAssertTrue(black.indices.allSatisfy { black[$0] == ($0 % 4 == 3 ? 255 : 0) })
                XCTAssertTrue(try program(saved).glyphs.isEmpty)
                if rotation == 0, let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("text-clip-knockout-\(mode).pdf"))
                }
            }
        }
    }

    @MainActor func testNativeRedactionRemovesTextClipGlyphs() async throws {
        func render(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        for mode in 4...7 {
            for rotation in [0, 90, 180, 270] {
                func document(_ body: String) throws -> Data {
                    try textModeFixture("""
                        q 2 w BT /T 20 Tf \(mode) Tr \(body) ET
                        0 0 1 rg 8 10 80 60 re f Q 0 g 65 22 5 5 re f
                        """, angle: rotation)
                }
                let mark = CGRect(x: mode == 5 || mode == 6 ? 12.2 : 14, y: 46, width: 0.3, height: 2)
                let source = try document("12 42 Td (B) Tj [(A)] TJ")
                let copy = try PDFRedactedCopy(source: source, pageCount: 1, regions: [1: [mark]], style: .erase)
                let expected = try PDFRedactedCopy(source: document("24 42 Td (A) Tj"), pageCount: 1,
                                                   regions: [1: [mark]], style: .erase)
                let scene = try program(copy.data)
                XCTAssertTrue(scene.glyphs.isEmpty)
                XCTAssertTrue(scene.resources.images.isEmpty)
                XCTAssertEqual(try PDFReadingSnapshot(data: copy.data).text(1).text, "")
                let actual = try await render(copy.data)
                let reference = try await render(expected.data)
                XCTAssertEqual(actual, reference, "mode \(mode), rotation \(rotation)")
                XCTAssertGreaterThan(actual.filter { $0 == 0 }.count, 900)
                if rotation == 0, let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("text-clip-\(mode).pdf"))
                }
            }
        }
    }

    @MainActor func testNativeRedactionEmptyAndNestedClips() async throws {
        func rendered(_ body: String, mark: CGRect) async throws -> Data {
            let source = try textModeFixture("q \(body) Q 65 22 5 5 re f")
            let copy = try PDFRedactedCopy(source: source, pageCount: 1, regions: [1: [mark]], style: .erase)
            let image = try await PDFMetalDocument(data: copy.data).pageImage(page: 1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let hit = CGRect(x: 14, y: 46, width: 1, height: 1)
        let empty = try await rendered("BT /T 20 Tf 7 Tr 12 42 Td (B) Tj ET 8 10 80 60 re f", mark: hit)
        let blank = try await rendered("", mark: hit)
        XCTAssertEqual(empty, blank)

        let outside = CGRect(x: 75, y: 20, width: 2, height: 2)
        let clipped = try await rendered("12 15 55 40 re 28 28 15 12 re W* n 16 20 40 30 re W n 10 10 60 60 re f", mark: outside)
        let expected = try await rendered("16 20 40 30 re 28 28 15 12 re f*", mark: outside)
        XCTAssertEqual(clipped, expected)
        XCTAssertNotEqual(clipped, blank)
    }

    @MainActor func testNativeRedactionSanitizesTextClippedImages() async throws {
        let source = try textModeFixture("""
            q BT /T 20 Tf 7 Tr 12 42 Td (BA) Tj ET
            24 0 0 12 12 42 cm /Im Do Q
            """)
        // The mark hits B above the image. The first sample must still
        // disappear because the surviving A only exposes the second one.
        let copy = try PDFRedactedCopy(source: source, pageCount: 1,
            regions: [1: [CGRect(x: 16, y: 55, width: 1, height: 0.5)]], style: .blackout)
        let scene = try program(copy.data)
        let image = try XCTUnwrap(scene.resources.images.values.first)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 1)
        XCTAssertEqual(Array(image.bytes.prefix(4)), [0, 0, 0, 0])
        XCTAssertEqual(Array(image.bytes.suffix(4)), [171, 205, 239, 255])
        let tile = try await PDFMetalDocument(data: copy.data).render(page: 1, pixels: CGSize(width: 320, height: 240))
        func pixel(_ x: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 4)
            tile.texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D((x - 8) * 4, 96, 1, 1), mipmapLevel: 0)
            return bytes
        }
        XCTAssertEqual(pixel(17), [255, 255, 255, 255])
        XCTAssertEqual(pixel(30), [239, 205, 171, 255])
        if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try copy.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("text-clip-image.pdf"))
        }
    }

    func testNativeRedactionCutsPathsAndComplexClips() throws {
        let mark = CGRect(x: 20, y: 20, width: 6, height: 6)
        let result = try PDFRedactedCopy(source: fixture("q /A gs 10 10 m 70 20 l 30 50 l h f Q"), pageCount: 1,
                                         regions: [1: [mark]], style: .erase)
        let scene = try program(result.data)
        XCTAssertTrue(scene.commands.contains {
            guard case .path(let elements, _) = $0 else { return false }
            return elements.count > 8
        })
        let data = fixture("10 10 m 70 20 l 30 50 l h W n 8 10 80 60 re f")
        let clipped = try PDFRedactedCopy(source: data, pageCount: 1, regions: [1: [mark]], style: .erase)
        let vector = try program(clipped.data)
        XCTAssertTrue(vector.resources.images.isEmpty)
        XCTAssertTrue(vector.commands.contains {
            if case .path(let elements, _) = $0 { return elements.count > 8 }
            return false
        })
        let raster = try PDFRedactedCopy(source: data, pageCount: 1, regions: [1: [mark]],
                                         style: .erase, resolution: .dpi300)
        XCTAssertFalse(raster.data.isEmpty)
    }

    @MainActor func testMetalReopensHighResolutionRedaction() async throws {
        let source = fixture("0 1 0 rg 0 0 600 480 re f", pageBoxes: "/MediaBox [0 0 600 480]")
        let result = try PDFRedactedCopy(source: source, pageCount: 1,
            regions: [1: [CGRect(x: 230, y: 220, width: 40, height: 40)]], style: .blackout, resolution: .dpi600)
        let tile = try await PDFMetalDocument(data: result.data).render(page: 1, pixels: CGSize(width: 600, height: 480))
        var bytes = [UInt8](repeating: 0, count: 600 * 480 * 4)
        tile.texture.getBytes(&bytes, bytesPerRow: 2400, from: MTLRegionMake2D(0, 0, 600, 480), mipmapLevel: 0)
        for y in 225..<255 {
            for x in 235..<265 {
                XCTAssertLessThan(bytes[(y * 600 + x) * 4 + 1], 8)
            }
        }
        XCTAssertGreaterThan(bytes[(240 * 600 + 300) * 4 + 1], 245)
    }

    @MainActor func testSearchableRedactionExcludesRotatedMaskAndHiddenSource() async throws {
        for rotation in [0, 90, 180, 270] {
            let original = fixture("BT /F 10 Tf 3 Tr 14 22 Td (HIDDEN) Tj ET", rotation: rotation,
                                   baseFont: "Helvetica")
            let copy = try PDFRedactedCopy(source: original, pageCount: 1,
                regions: [1: [CGRect(x: 20, y: 19, width: 16, height: 12)]], style: .erase)
            let mask = try XCTUnwrap(copy.masks[1]?.first)
            let blocked = PDFOCRLine(text: "BLOCKED", start: CGPoint(x: mask.midX, y: mask.minY - 1),
                                     end: CGPoint(x: mask.midX, y: mask.maxY + 1), height: 4)
            do {
                _ = try await copy.searchableData() { _ in [blocked] }
                XCTFail("All recognized text intersects the mark")
            } catch {
                XCTAssertTrue(String(describing: error).contains("No text recognized"))
            }
            let bytes = try await copy.searchableData() { input in
                guard input.words.isEmpty else { throw PDFUnsupported("original text leaked") }
                return [blocked, PDFOCRLine(text: "中文", start: CGPoint(x: 5, y: 3),
                                           end: CGPoint(x: 15, y: 3), height: 3)]
            }
            let saved = try PDFReadingDocument(data: bytes)
            let words = try await saved.words(1)
            XCTAssertEqual(words.map(\.text).joined(), "中文")
        }
    }

    @MainActor func testRedactionPreviewRegionMatchesPagePixels() async throws {
        let data = fixture("1 0 0 rg 19 23 40 21 re f 0 0 1 rg 42 35 10 18 re f")
        let renderer = try PDFMetalDocument(data: data)
        let size = CGSize(width: 80, height: 60)
        let rect = CGRect(x: 37, y: 41, width: 230, height: 170)
        let page = try await renderer.pageImage(page: 1, width: 320, size: size,
                                                 annotations: .omitted)
        let tile = try await renderer.pageRegion(page: 1, size: size, pixels: CGSize(width: 320, height: 240),
                                                 region: rect, annotations: .omitted)
        let whole = try XCTUnwrap(page.dataProvider?.data) as Data
        let part = try XCTUnwrap(tile.dataProvider?.data) as Data
        XCTAssertEqual(tile.width, 230)
        XCTAssertEqual(tile.height, 170)
        for row in 0..<tile.height {
            let start = (row + 41) * page.bytesPerRow + 37 * 4
            let offset = row * tile.bytesPerRow
            XCTAssertEqual(whole[start..<(start + 920)], part[offset..<(offset + 920)])
        }
    }

    func testRedactionRejectsInvalidAndOversizedResolution() throws {
        XCTAssertNil(PDFRedactedCopy.Resolution(rawValue: -1))
        XCTAssertEqual(PDFRedactedCopy.Resolution(rawValue: 0), .native)
        let huge = try XCTUnwrap(PDFRedactedCopy.Resolution(rawValue: Int.max))
        XCTAssertThrowsError(try PDFRedactedCopy(source: fixture(""), pageCount: 1,
            regions: [1: [CGRect(x: 20, y: 20, width: 10, height: 10)]], style: .erase, resolution: huge)) {
            XCTAssertTrue(String(describing: $0).contains("pixel budget"))
        }
    }

    func testRedactionAcrossHighResolutionTileBoundary() throws {
        let source = fixture("0 1 0 rg 0 0 1200 72 re f BT /F 10 Tf 486 33 Td (AB) Tj ET",
                             baseFont: "Helvetica", pageBoxes: "/MediaBox [0 0 1200 72]")
        let custom = try XCTUnwrap(PDFRedactedCopy.Resolution(rawValue: 857))
        for resolution in [PDFRedactedCopy.Resolution.dpi300, .dpi600, custom, .dpi1200] {
            let mark = CGRect(x: 480, y: 20, width: 30, height: 32)
            let result = try PDFRedactedCopy(source: source, pageCount: 1, regions: [1: [mark]],
                                              style: .blackout, resolution: resolution)
            let mask = try XCTUnwrap(result.masks[1]?.first)
            XCTAssertTrue(mask.contains(mark))
            let doc = try XCTUnwrap(PDFDocument(data: result.data))
            let page = try XCTUnwrap(doc.page(at: 0))
            XCTAssertEqual(page.bounds(for: .mediaBox), CGRect(x: 0, y: 0, width: 1200, height: 72))
            XCTAssertEqual(page.numberOfCharacters, 0)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let name = "redacted-wide-\(resolution.rawValue).pdf"
                try result.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }

    @MainActor func testRedactionReplacesPixelsInsteadOfCoveringSourceObjects() async throws {
        for angle in [0, 90, 180, 270] {
            let source = fixture("0 1 0 rg 8 10 80 60 re f BT /F 11 Tf 23 31 Td (Secret) Tj ET",
                rotation: angle, form: "1 0 0 rg 0 0 10 10 re f",
                annotation: """
                /Annots [
                << /Subtype /Square /Rect [21 26 63 42] /Contents (private-note) /AP << /N 5 0 R >> >>
                << /Subtype /Link /Rect [9 48 24 60] /A << /S /URI /URI (https://private.invalid/) >> >>
                ]
                """, second: "BT /F 10 Tf 22 30 Td (Hidden) Tj ET", baseFont: "Helvetica")
            let editor = try PDFEditingDocument(data: source)
            try await editor.apply([.init(page: 2, action: .square(CGRect(x: 50, y: 10, width: 12, height: 12),
                                                                    width: 1, color: .red))], expected: editor.revision)
            let revision = try await ViewerRevision.load(editor)
            var fragments = [PDFTextFragment]()
            for number in 1...2 {
                let text = try await revision.reader.text(number)
                fragments.append(try XCTUnwrap(text.fragment(0..<text.text.utf8.count)))
            }
            for style in [PDFRedactedCopy.Style.blackout, .erase] {
                let result = try await revision.redactedCopy(fragments, style: style, resolution: .dpi300)
                let output = try XCTUnwrap(PDFDocument(data: result.data))
                XCTAssertEqual(output.pageCount, 2)
                for marker in ["Secret", "Hidden", "private-note", "private.invalid", "/Prev ", "/Annots"] {
                    XCTAssertNil(result.data.range(of: Data(marker.utf8)))
                }
                XCTAssertTrue(output.findString("Secret", withOptions: []).isEmpty)
                for number in 1...2 {
                    let page = try XCTUnwrap(output.page(at: number - 1))
                    XCTAssertEqual(page.rotation, 0)
                    XCTAssertTrue(page.annotations.isEmpty)
                    XCTAssertEqual(page.numberOfCharacters, 0)
                    let box = page.bounds(for: .mediaBox)
                    let w = Int(box.width) * 4, h = Int(box.height) * 4
                    let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                        bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.scaleBy(x: 4, y: 4)
                    context.drawPDFPage(try XCTUnwrap(page.oraclePage))
                    let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                    let quads = fragments[number - 1].quads
                    XCTAssertFalse(quads.isEmpty)
                    for quad in quads {
                        let x = Int((quad.topLeft.x + quad.bottomRight.x) * 2)
                        let y = Int((quad.topLeft.y + quad.bottomRight.y) * 2)
                        let offset = (y * w + x) * 4
                        for channel in 0..<3 {
                            XCTAssertEqual(Int(bytes[offset + channel]), style == .blackout ? 0 : 255, accuracy: 2)
                        }
                    }
                    if number == 1 {
                        XCTAssertLessThan(bytes[0], 10)
                        XCTAssertGreaterThan(bytes[1], 245)
                    }
                }
                if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                    let name = "redacted-\(angle)-\(style).pdf"
                    try result.data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
                }
            }
            let unchanged = await editor.data
            XCTAssertEqual(unchanged, revision.copy.data)
            XCTAssertThrowsError(try PDFRedactedCopy(source: source, pageCount: 2,
                regions: [1: [CGRect(x: 100, y: 200, width: 10, height: 10)]], style: .erase))
        }
    }

    func testPrintCopyKeepsTextWithoutDocumentHistory() throws {
        let data = fixture("BT /F 10 Tf 12 45 Td (AB) Tj ET",
            annotation: "/Annots [<< /Subtype /Text /Rect [12 12 24 24] /Contents (PRIVATE_NOTE) /F 0 >>]",
            catalog: "/OpenAction << /S /URI /URI (PRIVATE_ACTION) >>",
            baseFont: "Helvetica", extraObjects: ["(PRIVATE_UNUSED)"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try PDFPrintPages(data).write(to: url)
        let bytes = try Data(contentsOf: url)
        XCTAssertNil(bytes.range(of: Data("PRIVATE_".utf8)))
        XCTAssertEqual(try PDFReadingSnapshot(data: bytes).text(1).text, "AB")
    }

    @MainActor func testPrintFlagsAndUnsavedRevision() async throws {
        let data = fixture("BT /F 10 Tf 10 48 Td (AB) Tj ET", rotation: 90,
            form: "1 0 0 rg 0 0 10 10 re f", annotation: """
            /Annots [
            << /Subtype /Square /F 0 /Rect [12 12 22 22] /AP << /N 5 0 R >> >>
            << /Subtype /Square /F 36 /Rect [24 24 34 34] /AP << /N << /Yes 5 0 R >> >> /AS /Yes >>
            << /Subtype /Square /F 6 /Rect [36 36 46 46] /AP << /N 5 0 R >> >>
            ]
            """, second: "0 g 20 20 20 20 re f", baseFont: "Helvetica")
        let editor = try PDFEditingDocument(data: data)
        try await editor.apply([.init(page: 1, action: .square(CGRect(x: 30, y: 48, width: 15, height: 20),
                                                              width: 2, color: .red))], expected: editor.revision)
        let revision = try await ViewerRevision.load(editor)
        let quartz = try await revision.image(1, width: 120, backend: .quartz)
        let plain = try await revision.image(1, width: 120, annotations: .omitted, backend: .quartz)
        let metalStarted = await revision.renderer.startedMetal
        XCTAssertFalse(metalStarted)
        XCTAssertEqual(quartz.width, 120)
        XCTAssertEqual(quartz.height, plain.height)
        func isRed(_ image: CGImage, _ x: Int, _ y: Int) throws -> Bool {
            let bytes = try pixels(image)
            let pos = y * image.bytesPerRow + 4 * x
            return bytes[pos + 2] > 160 && bytes[pos + 1] < 100
        }
        XCTAssertTrue(try isRed(quartz, 14, 18))
        XCTAssertFalse(try isRed(plain, 14, 18))
        XCTAssertFalse(try isRed(quartz, 38, 42))
        XCTAssertFalse(try isRed(quartz, 62, 66))
        XCTAssertTrue(try isRed(quartz, 60, 112))
        let before = try await revision.image(1, width: 120)
        let again = try await revision.image(1, width: 120, backend: .quartz)
        XCTAssertEqual(try pixels(again), try pixels(quartz))
        let nowStarted = await revision.renderer.startedMetal
        XCTAssertTrue(nowStarted)
        let printBitmap = try await revision.image(1, width: 120, annotations: .print)
        let displayed = try await revision.image(1, width: 120)
        func pixels(_ image: CGImage) throws -> Data { try XCTUnwrap(image.dataProvider?.data) as Data }
        XCTAssertNotEqual(try pixels(before), try pixels(printBitmap))
        XCTAssertEqual(try pixels(before), try pixels(displayed))
        let vector = try await revision.printSource()
        let flattened = try await ViewerRevision.load(PDFEditingDocument(data: vector))
        let flattenedImage = try await flattened.image(1, width: 120)
        XCTAssertEqual(try pixels(printBitmap), try pixels(flattenedImage))
        let result = try await capturePrint(revision)
        let doc = try PDFReadingDocument(data: result)
        XCTAssertEqual(doc.count, 2)
        let matches = try await doc.find("AB")
        XCTAssertEqual(matches.count, 1)
        let printed = try await ViewerRevision.load(PDFEditingDocument(data: result))
        XCTAssertEqual(printed.sizes, revision.sizes)
        let first = try await printed.image(1, width: 120)
        let bytes = try pixels(first)
        func red(_ x: Int, _ y: Int) -> Bool {
            let pos = y * first.bytesPerRow + 4 * x
            return bytes[pos + 2] > 160 && bytes[pos + 1] < 100
        }
        XCTAssertFalse(red(14, 18))
        XCTAssertTrue(red(38, 42))
        XCTAssertFalse(red(62, 66))
        XCTAssertTrue(red(60, 112))
        let unchanged = await editor.data
        XCTAssertEqual(unchanged, revision.copy.data)
    }

    @MainActor func testProtectedPrintPermissions() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        for permissions: CGPDFAccessPermissions in [[], .allowsLowQualityPrinting, .allowsHighQualityPrinting] {
            let allowed = !permissions.isEmpty
            let dpi = permissions.contains(.allowsHighQualityPrinting) ? 300 : 150
            let options = [kCGPDFContextOwnerPassword: "owner", kCGPDFContextUserPassword: "user",
                           kCGPDFContextAccessPermissions: NSNumber(value: permissions.rawValue)] as CFDictionary
            var box = CGRect(x: 0, y: 0, width: 144, height: 72)
            let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, options))
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 10, y: 15, width: 80, height: 24))
            context.endPDFPage()
            context.closePDF()
            let original = try Data(contentsOf: url)
            let revision = try await ViewerRevision.open(url, password: "user")
            XCTAssertThrowsError(try PDFEditingDocument(data: original))
            let unlocked = try openReadingSource(original, password: "user")
            let client = try XCTUnwrap(PDFDocument(data: original))
            XCTAssertEqual(client.permissionsStatus, .none)
            XCTAssertEqual(client.accessPermissions.rawValue, 0)
            XCTAssertTrue(client.unlock(withPassword: "user"))
            XCTAssertEqual(client.permissionsStatus, .user)
            XCTAssertEqual(client.accessPermissions, revision.reader.accessPermissions)
            XCTAssertEqual(client.accessPermissions.rawValue, UInt(unlocked.accessPermissions.rawValue & 255))
            XCTAssertFalse(client.allowsDocumentAssembly)
            XCTAssertFalse(client.allowsCommenting)
            XCTAssertFalse(client.allowsFormFieldEntry)
            XCTAssertNil(revision.editor)
            XCTAssertEqual(protectedPrintDPI(original), CGFloat(dpi))
            XCTAssertEqual(protectedPrintDPI(original, matching: try XCTUnwrap(client.documentRef)), CGFloat(dpi))
            XCTAssertEqual(protectedPrintDPI(Data(), matching: try XCTUnwrap(client.documentRef)), 150)
            XCTAssertEqual(revision.reader.allowsPrinting, allowed)
            XCTAssertFalse(revision.reader.allowsCopying)
            if allowed {
                let printed = try await capturePrint(revision)
                let result = try PDFReadingDocument(data: printed)
                XCTAssertEqual(result.count, 1)
                let words = try await result.words(1)
                XCTAssertTrue(words.isEmpty)
                XCTAssertNotNil(printed.range(of: Data("/Width \(2 * dpi)".utf8)))
                XCTAssertNotNil(printed.range(of: Data("/Height \(dpi)".utf8)))
            } else {
                do { _ = try await revision.printSource(); XCTFail("printed despite restrictions") }
                catch is PDFUnsupported {}
            }
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    @MainActor func testMoveSampleTextAndReopen() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let source = env["PDF_PRINT_SAMPLES"], let output = env["PDF_PRINT_OUTPUT"] else { return }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: source),
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "pdf" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let original = try Data(contentsOf: file)
            let editor = try PDFEditingDocument(data: original)
            let reader = try PDFReadingSnapshot(data: original)
            var edited = false
            for page in 1...reader.count {
                let objects = try await editor.pageObjects(page: page)
                let frame = CGRect(origin: .zero, size: try reader.geometry(page).size)
                let runs = objects.filter { item in
                    guard case .text(let text) = item.kind, !text.isEmpty else { return false }
                    return frame.contains(item.bounds.offsetBy(dx: 4, dy: 2))
                }
                guard runs.count >= 2 else { continue }
                let chosen = Array(runs.prefix(2))
                try await editor.moveObjects(chosen, by: CGSize(width: 4, height: 2))
                let url = URL(fileURLWithPath: output).appendingPathComponent("move-" + file.lastPathComponent)
                try await editor.save(to: url, expected: editor.revision)
                let revision = try await ViewerRevision.open(url)
                let copy = try XCTUnwrap(revision.editor)
                let actual = try await copy.pageObjects(page: page)
                XCTAssertEqual(objects.map(\.kind), actual.map(\.kind))
                for (old, new) in zip(objects, actual) {
                    let moved = chosen.contains { $0.id == old.id }
                    XCTAssertEqual(new.bounds.minX - old.bounds.minX, moved ? 4 : 0, accuracy: 0.001)
                    XCTAssertEqual(new.bounds.minY - old.bounds.minY, moved ? 2 : 0, accuracy: 0.001)
                }
                for backend in [PDFReferenceBackend.quartz, .mvg] {
                    _ = try await revision.image(page, width: 640, backend: backend)
                }
                XCTAssertEqual(try Data(contentsOf: file), original)
                print("Verified grouped text move and reopening", file.lastPathComponent, page, objects.count)
                edited = true
                break
            }
            XCTAssertTrue(edited, file.lastPathComponent)
        }
    }

    @MainActor func testPageImagesOnSampleBooks() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let source = env["PDF_PRINT_SAMPLES"], let output = env["PDF_PRINT_OUTPUT"] else { return }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: source),
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "pdf" }
        XCTAssertFalse(files.isEmpty)
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let image = try PDFStampImage(XCTUnwrap(context.makeImage()))
        for file in files {
            let original = try Data(contentsOf: file)
            let editor = try PDFEditingDocument(data: original)
            let before = try await editor.pageImages(page: 1)
            let rect = CGRect(x: 24, y: 24, width: 36, height: 36)
            try await editor.insertPageImage(image, page: 1, in: rect, expected: editor.revision)
            let inserted = try await editor.pageImages(page: 1)
            try await editor.updatePageImage(XCTUnwrap(inserted.last), offset: CGSize(width: 12, height: 10))
            let url = URL(fileURLWithPath: output).appendingPathComponent("image-" + file.lastPathComponent)
            try await editor.save(to: url, expected: editor.revision)
            let revision = try await ViewerRevision.open(url)
            let reopened = try XCTUnwrap(revision.editor)
            let actual = try await reopened.pageImages(page: 1)
            XCTAssertEqual(actual.count, before.count + 1)
            let item = try XCTUnwrap(actual.last)
            XCTAssertEqual(item.bounds.minX, 36, accuracy: 0.01)
            XCTAssertEqual(item.bounds.minY, 34, accuracy: 0.01)
            for backend in [PDFReferenceBackend.quartz, .mvg] {
                let rendered = try await revision.image(1, width: 640, backend: backend)
                let pixels = try XCTUnwrap(rendered.dataProvider?.data)
                let bytes = try XCTUnwrap(CFDataGetBytePtr(pixels))
                let k = CGFloat(rendered.width) / revision.sizes[0].width
                let index = Int(item.bounds.midY * k) * rendered.bytesPerRow + Int(item.bounds.midX * k) * 4
                guard index >= 0, index + 2 < CFDataGetLength(pixels) else { return XCTFail("image sample bounds") }
                XCTAssertLessThan(bytes[index + 1], 20)
                XCTAssertGreaterThan(max(bytes[index], bytes[index + 2]), 230)
            }
            try await reopened.deletePageImage(item)
            let remaining = try await reopened.pageImages(page: 1)
            XCTAssertEqual(remaining.map(\.bounds), before.map(\.bounds))
            XCTAssertEqual(try Data(contentsOf: file), original)
            print("Verified page image save, move and deletion", file.lastPathComponent)
        }
    }

    @MainActor func testMetalViewerAgainstReferenceOnSamplePages() async throws {
        guard let source = ProcessInfo.processInfo.environment["PDF_PRINT_SAMPLES"] else { return }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: source),
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "pdf" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let revision = try await ViewerRevision.open(file)
            var ink = [PDFReferenceBackend: Int]()
            for page in 1...revision.reader.count {
                let quartz = try await revision.image(page, width: 320, backend: .quartz)
                let metal = try await revision.image(page, width: 320, backend: .mvg)
                XCTAssertEqual(quartz.width, metal.width)
                XCTAssertEqual(quartz.height, metal.height)
                for (backend, image) in [(PDFReferenceBackend.quartz, quartz), (.mvg, metal)] {
                    let data = try XCTUnwrap(image.dataProvider?.data)
                    let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
                    var dark = 0
                    for i in stride(from: 0, to: CFDataGetLength(data), by: 4) where bytes[i + 1] < 200 {
                        dark += 1
                    }
                    ink[backend, default: 0] += dark
                }
            }
            XCTAssertGreaterThan(ink[.quartz, default: 0], 0)
            XCTAssertGreaterThan(ink[.mvg, default: 0], 0)
            print("Verified Metal against reference", revision.reader.count, file.lastPathComponent, ink)
        }
    }

    func testPrintExportPreservesDestinationOnCancellation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("Saved.pdf")
        let previous = fixture("0 g 10 10 20 20 re f")
        try previous.write(to: target)
        let data = fixture("0 g 12 20 40 20 re f", rotation: 90, second: "0 g 40 30 10 10 re f")
        let task = Task {
            let pages = try PDFPrintPages(data)
            withUnsafeCurrentTask { $0?.cancel() }
            try pages.write(to: target)
        }
        do {
            try await task.value
            XCTFail("Cancelled print export succeeded")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: target), previous)
        let pages = try PDFPrintPages(data)
        try pages.write(to: target)
        let reopened = try PDFPrintPages(Data(contentsOf: target), pageSizes: pages.pageSizes)
        XCTAssertEqual(reopened.pageSizes.count, 2)
        XCTAssertThrowsError(try pages.write(to: dir))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["Saved.pdf"])
    }

    @MainActor func testPrintBooksWhenProvided() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let source = env["PDF_PRINT_SAMPLES"], let output = env["PDF_PRINT_OUTPUT"] else { return }
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: source),
            includingPropertiesForKeys: nil).filter { $0.pathExtension == "pdf" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let revision = try await ViewerRevision.open(file)
            let data = try await capturePrint(revision)
            let pages = try PDFPrintPages(data, pageSizes: revision.sizes.map { Size2D(width: $0.width, height: $0.height) })
            XCTAssertEqual(pages.pageSizes.count, revision.reader.count)
            try data.write(to: URL(fileURLWithPath: output).appendingPathComponent("print-" + file.lastPathComponent),
                           options: .withoutOverwriting)
            print("Verified print sizes", pages.pageSizes.count, file.lastPathComponent)
        }
    }
}

#if os(macOS)
import AppKit

extension ProgramTests {
    @MainActor func testNativeWordAndLineDrag() throws {
        _ = NSApplication.shared
        let stream = "BT /G 8 Tf 16 50 Td (abc def) Tj 0 -24 Td (ghi jkl) Tj ET"
        let doc = try XCTUnwrap(PDFDocument(data: fixture(stream, rotation: 90, baseFont: "Helvetica")))
        let page = try XCTUnwrap(doc.page(at: 0))
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        let host = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        defer { host.close() }
        host.contentView = view
        view.document = doc
        view.autoScales = true
        view.layoutDocumentView()
        func mouse(_ type: NSEvent.EventType, _ index: Int, _ clicks: Int) throws -> NSEvent {
            let box = page.characterBounds(at: index)
            let point = view.convert(CGPoint(x: box.midX, y: box.midY), from: page)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil as NSView?),
                modifierFlags: [], timestamp: 1, windowNumber: host.windowNumber, context: nil,
                eventNumber: 0, clickCount: clicks, pressure: 1))
        }
        for (start, end) in [(5, 9), (9, 5)] {
            for clicks in [2, 3] {
                view.mouseDown(with: try mouse(.leftMouseDown, start, clicks))
                view.mouseDragged(with: try mouse(.leftMouseDragged, end, clicks))
                view.mouseUp(with: try mouse(.leftMouseUp, end, clicks))
                XCTAssertEqual(view.currentSelection?.string, clicks == 2 ? "def\nghi" : "abc def\nghi jkl")
            }
        }
    }

    func testNativeArtworkMasksAndMarkedBounds() throws {
        PDFMetalDocument.installPageDrawing()
        let paper = Rect2D(x: 12, y: -10, width: 80, height: 64)
        let mask = Rect2D(x: 12, y: 22, width: 80, height: 32)
        let output = try PDFOutput()
        try output.drawPage(in: paper) { target in
            try target.composite(in: paper, width: 160, height: 128, clearing: [mask]) { scratch in
                scratch.setFillColor(gray: 0, alpha: 1)
                scratch.fill(paper)
            }
        }
        let sheet = try XCTUnwrap(PDFDocumentRef(data: output.finish()).page(at: 1))
        let bounds = try XCTUnwrap(PDFPageRaster.markedBounds(sheet, in: paper))
        XCTAssertEqual(bounds.minX, paper.minX, accuracy: 0.1)
        XCTAssertEqual(bounds.minY, paper.minY, accuracy: 0.1)
        XCTAssertEqual(bounds.maxX, paper.maxX, accuracy: 0.1)
        XCTAssertEqual(bounds.maxY, mask.minY, accuracy: 0.1)
        let tile = try PDFPageRaster.tile(sheet, geometry: PageGeometry(sheet), columns: 160, rows: 128,
                                          x: 0, y: 0, width: 160, height: 128, opaque: false)
        XCTAssertEqual(tile.bytes[32 * tile.bytesPerRow + 4 * 80 + 3], 0)
        XCTAssertEqual(tile.bytes[96 * tile.bytesPerRow + 4 * 80 + 3], 255)
    }

    func testNativePrintReplayAndEditGeometry() throws {
        let pages = try PDFPrintPages(fixture("0 g 8 10 80 60 re f"))
        let paper = Rect2D(x: 0, y: 0, width: 120, height: 160)
        let output = try PDFOutput()
        try output.drawPage(in: paper) { target in
            try pages.render(0, in: paper, context: target, scalingMode: .pageScaleToFit, autoRotate: true)
        }
        let document = try PDFDocumentRef(data: output.finish())
        let sheet = try XCTUnwrap(document.page(at: 1))
        XCTAssertEqual(sheet.bounds2D(.mediaBox), paper)
        let program = try PageProgram(source: .stored(sheet), geometry: PageGeometry(sheet),
                                      cache: PageFontCache(), annotations: .omitted, redactionCuts: [])
        let paths = program.commands.compactMap { command -> Rect2D? in
            guard case .path(let path, _) = command else { return nil }
            return try? PDFContour(path).boundingBox
        }
        XCTAssertEqual(paths, [paper])
        let edit = PDFPageEdit.square(CGRect(x: 1, y: 2, width: 30, height: 25), width: 2, color: .red)
        guard case .square(let frame, _, _) = edit else { return XCTFail("square") }
        XCTAssertEqual(frame, Rect2D(x: 1, y: 2, width: 30, height: 25))
        let start = Point2D(x: 1, y: 2)
        let end = Point2D(x: 12, y: 3)
        let line = PDFPageEdit.line(from: start, to: end, arrow: true, width: 1, color: .red)
        guard case .line(let a, let b, _, _, _) = line else { return XCTFail("line") }
        XCTAssertEqual(a, start)
        XCTAssertEqual(b, end)
    }

    func testPrintScalingAndOrientation() throws {
        let pages = try PDFPrintPages(fixture("0 g -100 -100 400 400 re f"))
        func area(_ mode: PDFPrintScalingMode, _ rotate: Bool, _ width: Int, _ height: Int) throws -> Int {
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            let paper = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(paper)
            try pages.render(0, in: Rect2D(paper), context: context, scalingMode: mode, autoRotate: rotate)
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return (0..<(width * height)).filter { bytes[$0] < 128 }.count
        }
        XCTAssertEqual(try area(.pageScaleNone, false, 160, 120), 80 * 60)
        XCTAssertEqual(try area(.pageScaleDownToFit, false, 160, 120), 80 * 60)
        XCTAssertEqual(try area(.pageScaleToFit, false, 160, 120), 160 * 120)
        XCTAssertEqual(try area(.pageScaleToFit, true, 120, 160), 120 * 160)
        XCTAssertEqual(try area(.pageScaleToFit, false, 120, 160), 120 * 90)
        XCTAssertEqual(try area(.pageScaleDownToFit, false, 40, 40), 40 * 30)
        XCTAssertEqual(try area(.pageScaleNone, false, 40, 40), 40 * 40)
    }

    @MainActor func testPrintSheetSavesMultiplePages() throws {
        _ = NSApplication.shared
        let data = fixture("0 g 11 20 30 30 re f", second: "1 0 0 rg 10 10 25 25 re f")
        let document = try XCTUnwrap(PDFCore.PDFDocument(data: data))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let info = NSPrintInfo(dictionary: [:])
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        let operation = try XCTUnwrap(document.printOperation(for: info, scalingMode: .pageScaleDownToFit,
                                                               autoRotate: true))
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        guard operation.printInfo.jobDisposition == .save,
              operation.printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] as? URL == url else {
            return XCTFail("test requires local PDF output")
        }
        XCTAssertTrue(operation.run())
        let result = try XCTUnwrap(CGPDFDocument(url as CFURL))
        XCTAssertEqual(result.numberOfPages, 2)
        for i in 1...2 {
            let page = try XCTUnwrap(result.page(at: i))
            let image = try XCTUnwrap(CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8,
                bytesPerRow: 4096, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            image.setFillColor(gray: 1, alpha: 1)
            image.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
            image.drawPDFPage(page)
            let bytes = try XCTUnwrap(image.data).assumingMemoryBound(to: UInt8.self)
            let ink = stride(from: 0, to: 4096 * 1024, by: 4).filter { bytes[$0 + 1] < 60 }
            XCTAssertGreaterThan(ink.count, 400)
            XCTAssertTrue(ink.allSatisfy { (bytes[$0] > 160) == (i == 2) })
        }
    }
}
#endif

extension ProgramTests {
    @MainActor func testCitationUTF16AndReadOnlyImage() async throws {
        let data = fixture("BT /F 10 Tf 3 Tr 12 45 Td <0001000200010002> Tj ET", rotation: 90, ocr: true)
        let reader = try PDFReadingDocument(data: data)
        let page = try await reader.text(1)
        let parts = try page.passage(utf16: [0..<1, 4..<6])
        XCTAssertEqual(parts.map(\.text), ["中", "😀"])
        XCTAssertEqual(parts.last?.utf8, 10..<14)
        XCTAssertEqual(parts.last?.quads, page.clusters.last?.quads)
        XCTAssertThrowsError(try page.passage(utf16: [1..<2]))
        XCTAssertThrowsError(try page.passage(utf16: [3..<6, 0..<3]))
        XCTAssertThrowsError(try page.passage(utf16: [0..<7]))
        XCTAssertThrowsError(try page.passage(utf16: [0..<3, 1..<3]))
        let renderer = try PDFMetalDocument(data: data)
        let image = try await renderer.pageImage(page: 1, width: 120)
        XCTAssertEqual(image.width, 120)
        XCTAssertEqual(image.height, 160)
        do { _ = try await renderer.pageImage(page: 1, width: .nan); XCTFail("invalid width") }
        catch is PDFUnsupported {}
    }
}

extension ProgramTests {
    func testStoredBilevelImages() throws {
        func raster(_ hex: String, _ filter: String, _ params: String, extra: [String] = []) throws -> [UInt8] {
            let payload = hex + ">"
            let image = """
            << /Type /XObject /Subtype /Image /Width 8 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 1
            /Filter [/ASCIIHexDecode /\(filter)] /DecodeParms [null << \(params) >>] /Length \(payload.utf8.count) >>
            stream
            \(payload)
            endstream
            """
            let source = fixture("q 40 0 0 10 12 15 cm /P Do Q",
                annotation: "/Resources << /XObject << /P 10 0 R >> >>", extraObjects: [image] + extra)
            let snapshot = try PDFReadingSnapshot(data: source)
            let page = try XCTUnwrap(snapshot.documentRef?.page(at: 1))
            let program = try PageProgram(page: page, geometry: PageGeometry(page))
            XCTAssertNotNil(snapshot.documentRef)
            return try XCTUnwrap(program.resources.images.values.first).bytes
        }
        let black: [UInt8] = (0..<32).map { $0 % 4 == 3 ? 255 : 0 }
        let fax = "/Columns 8 /Rows 1 /EndOfBlock false"
        XCTAssertEqual(try raster("26A280", "CCITTFaxDecode", fax + " /K -1"), black)
        XCTAssertEqual(try raster("3514", "CCF", fax), black)
        XCTAssertEqual(try raster("98", "CCF", fax + " /BlackIs1 true"), black)
        XCTAssertThrowsError(try raster("00", "CCF", fax))
        let page = "000000013000010000001300000008000000010000000000000000000000"
        let region = "000000022600010000001700000008000000010000000000000000000126A2800000"
        let globals = "000000003E00000000000400000000>"
        XCTAssertEqual(try raster(page + region, "JBIG2Decode", "/JBIG2Globals 11 0 R",
            extra: ["<< /Filter /ASCIIHexDecode /Length \(globals.utf8.count) >>\nstream\n\(globals)\nendstream"]), black)
        XCTAssertThrowsError(try raster(page + region.dropLast(2), "JBIG2Decode", ""))
        XCTAssertThrowsError(try raster(page + region, "JBIG2Decode", "/JBIG2Globals 10 0 R"))
    }
}
