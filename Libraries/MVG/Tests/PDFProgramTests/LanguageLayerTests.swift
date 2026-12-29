import CoreGraphics
import Foundation
@testable @_spi(PDFRendering) import PDFCore
@testable import PDFViewer
import XCTest

final class LanguageLayerTests: XCTestCase {
    private func layers(_ entries: [String], rules: String? = nil) -> Data {
        let targets = "10 0 R 11 0 R 12 0 R"
        let usage = rules ?? """
            << /Event /View /Category [/Language /View /Print /Export /Zoom] /OCGs [\(targets)] >>
            << /Event /Print /Category [/Language] /OCGs [\(targets)] >>
            """
        return fixture("""
            /OC /A BDC BT /F 10 Tf 14 40 Td (AAA) Tj ET EMC
            /OC /B BDC BT /F 10 Tf 35 40 Td (BBB) Tj ET EMC
            /OC /C BDC BT /F 10 Tf 55 40 Td (CCC) Tj ET EMC
            """, form: "0 0 10 10 re f", annotation: """
            /Resources << /Font << /F 6 0 R >> /Properties << /A 10 0 R /B 11 0 R /C 12 0 R >> >>
            /Annots [<< /Subtype /Stamp /Rect [14 20 26 32] /AP << /N 5 0 R >> /F 4 /OC 10 0 R >>
                     << /Subtype /Stamp /Rect [35 20 47 32] /AP << /N 5 0 R >> /F 4 /OC 11 0 R >>
                     << /Subtype /Stamp /Rect [55 20 67 32] /AP << /N 5 0 R >> /F 4 /OC 12 0 R >>]
            """, catalog: "/OCProperties << /OCGs [\(targets)] /D << /AS [\(usage)] >> >>",
            baseFont: "Courier", extraObjects: entries.map {
                "<< /Type /OCG /Name (Translation) /Usage << \($0) >> >>"
            })
    }

    private func visibility(_ data: Data, _ language: String) throws -> [Bool] {
        let document = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: data as CFData)!))
        defer { withExtendedLifetime(document) {} }
        let page = try XCTUnwrap(document.page(at: 1))
        let layers = try OptionalContent(page, printing: false, zoom: 1, language: language)
        let resources = try XCTUnwrap(dict(XCTUnwrap(page.dictionary), "Resources"))
        let properties = try XCTUnwrap(dict(resources, "Properties"))
        return try ["A", "B", "C"].map { try layers.visible(XCTUnwrap(dict(properties, $0))) }
    }

    func testExactAndPreferredLanguageWithinEachRule() throws {
        let entries = ["/Language << /Lang (en-GB) /Preferred /ON >>",
                       "/Language << /Lang (EN-US) >>",
                       "/Language << /Lang (en-us) /Preferred /OFF >>"]
        let data = layers(entries)
        XCTAssertEqual(try visibility(data, "en_US"), [false, true, true])
        XCTAssertEqual(try visibility(data, "en-AU"), [true, false, false])
        XCTAssertEqual(try visibility(data, "fr-FR"), [false, false, false])
        let split = layers(entries, rules: """
            << /Event /View /Category [/Language] /OCGs [10 0 R] >>
            << /Event /View /Category [/Language] /OCGs [11 0 R 12 0 R] >>
            """)
        XCTAssertEqual(try visibility(split, "en-US"), [true, true, true])
        let scripts = layers(["/Language << /Lang (zh-Hans-CN) /Preferred /ON >>",
                              "/Language << /Lang (zh-Hant-TW) >>", ""])
        XCTAssertEqual(try visibility(scripts, "zh-Hant-TW"), [false, true, true])
    }

    func testInvalidLanguageMetadata() throws {
        for invalid in ["", "/Lang /en", "/Lang (en--US)", "/Lang (fr) /Preferred /Maybe"] {
            XCTAssertThrowsError(try visibility(layers(["/Language << \(invalid) >>", "", ""]), "fr"))
        }
    }

    @MainActor func testLanguageLayerEditingPrintingAndZoom() async throws {
        let current = OptionalContent.applicationLanguage
        let source = layers(["/Language << /Lang (\(current)-other) /Preferred /ON >>",
                             "/Language << /Lang (\(current)) >> /Zoom << /max 2 >>",
                             "/Language << /Lang (\(current)-variant) >>"])
        let editor = try PDFEditingDocument(data: source)
        let runs = try await editor.bodyRuns(page: 1)
        XCTAssertEqual(runs.map(\.text), ["BBB"])
        try await editor.correct(XCTUnwrap(runs.first), text: "CAB")
        let saved = await editor.data
        let revision = try await ViewerRevision.load(PDFEditingDocument(data: saved))
        let reader = revision.reader
        XCTAssertTrue(reader.usesZoomLayers)
        let hidden = try await reader.find("AAA")
        XCTAssertTrue(hidden.isEmpty)
        for (width, expected) in [(CGFloat(80), "CAB"), (160, "")] {
            let page = try await reader.text(1, displayWidth: width)
            let marks = try await reader.annotations(1, displayWidth: width)
            XCTAssertEqual(page.text, expected)
            XCTAssertEqual(marks.map(\.id), expected.isEmpty ? [] : [1])
        }
        for (mode, scale, visible) in [(AnnotationMode.screen, CGFloat(4), true), (.screen, 2, false), (.print, 2, true)] {
            let image = try await revision.image(1, width: 320, annotations: mode, displayScale: scale)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            let pixels = [20, 41, 61].map { bytes[44 * 4 * image.bytesPerRow + ($0 - 8) * 16] }
            XCTAssertEqual(pixels, visible ? [255, 0, 255] : [255, 255, 255])
        }
    }
}
