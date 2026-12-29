import CoreGraphics
import Foundation
@testable @_spi(PDFRendering) import PDFCore
@testable import PDFRenderer
import XCTest

final class AnnotationColorTests: XCTestCase {
    @MainActor private func pixels(_ data: Data, _ mode: AnnotationMode = .screen) async throws -> Data {
        let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320,
            size: CGSize(width: 80, height: 60), annotations: mode)
        return try XCTUnwrap(image.dataProvider?.data) as Data
    }

    @MainActor func testViewerRecolorAndPrint() async throws {
        let quads = "/QuadPoints [20 48 58 48 20 24 58 24]"
        let blue = PDFInkColor(red: 0, green: 0.25, blue: 1)
        for (kind, geometry) in [
            ("Highlight", quads), ("Underline", quads), ("Squiggly", quads), ("StrikeOut", quads),
            ("Text", "/Name /Key"), ("Square", "/IC [1 1 0] /ca .75"), ("Circle", "/IC [0 1 0]"),
            ("Ink", "/InkList [[20 22 32 40 50 24]]"), ("Line", "/L [22 25 53 44] /LE [/None /OpenArrow]"),
            ("PolyLine", "/Vertices [22 25 32 44 53 25]"), ("Polygon", "/Vertices [22 25 32 44 53 25]")
        ] {
            func file(_ components: String) -> Data {
                fixture("", annotation: """
                    /Annots [<< /Subtype /\(kind) /Rect [18 20 60 50] /F 4 /NM (same) /C [\(components)]
                    /CA .5 /T (Reviewer) \(geometry) >>]
                    """)
            }
            let source = file(".25")
            let baseline = try await pixels(source)
            let editor = try PDFEditingDocument(data: source)
            let initial = try await PDFReadingDocument(data: source).annotations(1)
            XCTAssertEqual(initial.first?.annotationColor, PDFInkColor(red: 0.25, green: 0.25, blue: 0.25))
            var update = PDFEdit(page: 1, action: .comment(index: 0, text: "Updated"))
            update.annotationColor = blue
            try await editor.apply([update], expected: editor.revision)
            let saved = await editor.data
            let actual = try await pixels(saved)
            let expected = try await pixels(file("0 .25 1"))
            let printed = try await pixels(saved, .print)
            XCTAssertNotEqual(baseline, actual, kind)
            XCTAssertEqual(expected, actual, kind)
            XCTAssertEqual(printed, actual, kind)
            let result = try await PDFReadingDocument(data: saved).annotations(1)
            XCTAssertEqual(result.first?.annotationColor, blue)
            XCTAssertEqual(result.first?.identifier, "same")
            XCTAssertEqual(result.first?.author, "Reviewer")
            XCTAssertEqual(result.first?.contents, "Updated")
            await editor.undo()
            let undone = await editor.data
            XCTAssertEqual(undone, source)
            await editor.redo()
            let redone = await editor.data
            XCTAssertEqual(redone, saved)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("color-\(kind).pdf"))
            }
        }
    }

    @MainActor func testColorStyleAndRepliesStayTogether() async throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
        let mark = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 40, height: 20),
                                 forType: .highlight, withProperties: nil)
        doc.page(at: 0)?.addAnnotation(mark)
        let editor = try PDFEditingDocument(data: doc.serialized())
        try await editor.apply([.init(page: 1, action: .reply(index: 0, text: "Reply", author: "R"))],
                               expected: editor.revision)
        var edit = PDFEdit(page: 1, action: .comment(index: 0, text: "Changed"))
        edit.markupStyle = .underline
        edit.annotationColor = PDFInkColor(red: 0, green: 0, blue: 1)
        try await editor.apply([edit], expected: editor.revision)
        let saved = await editor.data
        let result = try await PDFReadingDocument(data: saved).annotations(1)
        XCTAssertEqual(result.first?.kind, "Underline")
        XCTAssertEqual(result.first?.annotationColor, edit.annotationColor)
        XCTAssertEqual(result.first { $0.contents == "Reply" }?.replyTo, 0)
    }

    @MainActor func testCMYKAndInvalidColor() async throws {
        let data = fixture("", annotation: "/Annots [<< /Subtype /Text /Rect [20 20 40 40] /C [1 0 0 0] >>]")
        let items = try await PDFReadingDocument(data: data).annotations(1)
        let color = try XCTUnwrap(items.first?.annotationColor)
        XCTAssertGreaterThan(color.b, color.r)
        let editor = try PDFEditingDocument(data: data)
        var edit = PDFEdit(page: 1, action: .comment(index: 0, text: "Rejected"))
        edit.annotationColor = PDFInkColor(red: .nan, green: 0, blue: 0)
        do {
            try await editor.apply([edit], expected: editor.revision)
            XCTFail("Invalid RGB accepted")
        } catch is PDFUnsupported {}
        let unchanged = await editor.data
        XCTAssertEqual(data, unchanged)
    }
}
