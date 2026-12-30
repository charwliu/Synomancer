import CoreGraphics
import Foundation
@testable @_spi(PDFRendering) import PDFCore
@testable import PDFRenderer
import XCTest

final class AnnotationOpacityTests: XCTestCase {
    @MainActor private func pixels(_ data: Data, _ mode: AnnotationMode = .screen) async throws -> Data {
        let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320,
            size: CGSize(width: 80, height: 60), annotations: mode)
        return try XCTUnwrap(image.dataProvider?.data) as Data
    }

    @MainActor func testStrokeOpacityPreservesInheritedFill() async throws {
        for kind in ["Square", "Circle", "Polygon"] {
            func source(_ style: String) -> Data {
                let vertices = kind == "Polygon" ? "/Vertices [20 22 40 48 60 22]" : ""
                return fixture("", annotation: """
                    /Annots [<< /Subtype /\(kind) /Rect [18 20 62 50] /F 4 /C [0 0 1] /BS << /W 3 >>
                    /NM (Original) /T (A) \(vertices) \(style) >>]
                    """)
            }
            let initial = source("/CA .5 /IC [.25]")
            let editor = try PDFEditingDocument(data: initial)
            var update = PDFEdit(page: 1, action: .comment(index: 0, text: "Test"))
            update.annotationOpacity = 0.125
            try await editor.apply([update], expected: editor.revision)
            let saved = await editor.data
            let result = try await PDFReadingDocument(data: saved).annotations(1)
            XCTAssertEqual(result.first?.annotationOpacity, 0.125)
            XCTAssertEqual(result.first?.interiorOpacity, 0.5)
            let image = try await pixels(saved)
            let expected = try await pixels(source("/CA .125 /IC [.25] /ca .5"))
            XCTAssertEqual(image, expected, kind)
            update.annotationOpacity = nil
            update.interior = .fill(color: nil, opacity: 0.75)
            try await editor.apply([update], expected: editor.revision)
            let changed = await editor.data
            let printed = try await pixels(changed, .print)
            let filled = try await pixels(source("/CA .125 /IC [.25] /ca .75"))
            XCTAssertEqual(printed, filled, kind)
            XCTAssertNotEqual(image, printed)
            let pdf = try XCTUnwrap(CGPDFDocument(try XCTUnwrap(CGDataProvider(data: changed as CFData))))
            let entries = try XCTUnwrap(list(try XCTUnwrap(pdf.page(at: 1)?.dictionary), "Annots"))
            var item: CGPDFDictionaryRef?
            XCTAssertTrue(CGPDFArrayGetDictionary(entries, 0, &item))
            XCTAssertEqual(try numbers(list(XCTUnwrap(item), "IC"), 1), [0.25])
            update.interior = .clear
            try await editor.apply([update], expected: editor.revision)
            let cleared = await editor.data
            let outline = try await pixels(cleared)
            let empty = try await pixels(source("/CA .125"))
            XCTAssertEqual(outline, empty)
            update.interior = .fill(color: PDFInkColor(red: 1, green: 0, blue: 0), opacity: 0.25)
            try await editor.apply([update], expected: editor.revision)
            let red = await editor.data
            let final = try await pixels(red)
            let redReference = try await pixels(source("/CA .125 /IC [1 0 0] /ca .25"))
            XCTAssertEqual(final, redReference)
            let marks = try await PDFReadingDocument(data: red).annotations(1)
            XCTAssertEqual(marks.first?.identifier, "Original")
            XCTAssertEqual(marks.first?.author, "A")
            XCTAssertEqual(marks.first?.interiorOpacity, 0.25)
            await editor.undo()
            let undone = await editor.data
            XCTAssertEqual(undone, cleared)
            await editor.redo()
            let redone = await editor.data
            XCTAssertEqual(redone, red)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try red.write(to: URL(fileURLWithPath: dir).appendingPathComponent("opacity-\(kind).pdf"))
            }
        }
    }

    @MainActor func testExplicitOpacityAndInvalidUpdates() async throws {
        let data = fixture("", annotation: """
            /Annots [<< /Subtype /Underline /Rect [18 20 62 50] /F 4 /C [1 0 0]
            /QuadPoints [20 48 60 48 20 22 60 22] >>]
            """)
        let editor = try PDFEditingDocument(data: data)
        var edit = PDFEdit(page: 1, action: .comment(index: 0, text: "Updated"))
        edit.markupStyle = .highlight
        edit.annotationOpacity = 0.25
        try await editor.apply([edit], expected: editor.revision)
        let saved = await editor.data
        let items = try await PDFReadingDocument(data: saved).annotations(1)
        XCTAssertEqual(items.first?.annotationOpacity, 0.25)
        XCTAssertEqual(items.first?.kind, "Highlight")
        for value in [-0.01, 1.01, Double.nan, .infinity, 0.5] {
            edit.annotationOpacity = value
            if value == 0.5 { edit.interior = .fill(color: .yellow, opacity: 1) }
            do {
                try await editor.apply([edit], expected: editor.revision)
                XCTFail("Invalid update accepted")
            } catch is PDFUnsupported {}
            let unchanged = await editor.data
            XCTAssertEqual(unchanged, saved)
        }
    }
}
