import CoreGraphics
import Foundation
@testable @_spi(PDFRendering) import PDFCore
@testable import PDFRenderer
import XCTest

final class AnnotationStrokeTests: XCTestCase {
    @MainActor private func pixels(_ data: Data, _ mode: AnnotationMode = .screen) async throws -> Data {
        let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320,
            size: CGSize(width: 80, height: 60), annotations: mode)
        return try XCTUnwrap(image.dataProvider?.data) as Data
    }

    @MainActor func testStrokeGrowthWithoutClipping() async throws {
        for (kind, path) in [
            ("Line", "/L [28 32 64 42]"), ("PolyLine", "/Vertices [28 32 45 32 64 42]"),
            ("Polygon", "/Vertices [28 32 45 32 64 42]"), ("Ink", "/InkList [[28 32 45 32 64 42]]"),
            ("Circle", ""), ("Square", "")
        ] {
            func sample(_ rect: String, _ border: String) -> Data {
                fixture("", annotation: """
                    /Annots [<< /Subtype /\(kind) /F 4 /Rect [\(rect)] /C [0 0 1] /NM (original) /CA .5
                    /T (Reviewer) \(path) \(border) >>]
                    """)
            }
            let data = sample("27 31 65 43", "/Border [0 0 2 [2 1 1]]")
            let editor = try PDFEditingDocument(data: data)
            let original = try await PDFReadingDocument(data: data).annotations(1)
            // A width-only edit leaves the shape unspecified. Reading the
            // annotation back must recover its original concrete subtype.
            func persisted(_ stroke: PDFAnnotationStroke) -> PDFAnnotationStroke {
                var expected = stroke
                if kind == "Circle" { expected.boxShape = .ellipse }
                if kind == "Square" { expected.boxShape = .rectangle }
                return expected
            }
            XCTAssertEqual(original.first?.annotationStroke, persisted(.init(width: 2, dash: [2, 1, 1])), kind)
            let ends = kind == "Line" || kind == "PolyLine"
            let pen = PDFAnnotationStroke(width: 4, dash: [6, 3], start: ends ? .diamond : .none,
                                          end: ends ? .closedArrow : .none)
            var edit = PDFEdit(page: 1, action: .comment(index: 0, text: "New"))
            edit.annotationStroke = pen
            if ends { edit.interior = .fill(color: PDFInkColor(red: 1, green: 0, blue: 0), opacity: 0.75) }
            try await editor.apply([edit], expected: editor.revision)
            let saved = await editor.data
            let marks = try await PDFReadingDocument(data: saved).annotations(1)
            let mark = try XCTUnwrap(marks.first)
            XCTAssertEqual(mark.annotationStroke, persisted(pen), kind)
            XCTAssertEqual(mark.identifier, "original")
            XCTAssertEqual(mark.author, "Reviewer")
            XCTAssertEqual(mark.annotationOpacity, 0.5)
            XCTAssertGreaterThan(mark.bounds.width, 38)
            let extras = ends ? "/LE [/Diamond /ClosedArrow] /IC [1 0 0] /ca .75" : ""
            let reference = sample(path.isEmpty ? "26 30 66 44" : "10 12 86 68",
                                   "/BS << /S /D /W 4 /D [6 3] >> " + extras)
            let actual = try await pixels(saved)
            let expected = try await pixels(reference)
            let printed = try await pixels(saved, .print)
            XCTAssertEqual(actual, expected, kind)
            XCTAssertEqual(actual, printed, kind)
            edit.annotationStroke = PDFAnnotationStroke(width: 4)
            try await editor.apply([edit], expected: editor.revision)
            let solid = await editor.data
            let solidImage = try await pixels(solid)
            XCTAssertNotEqual(solidImage, actual, kind)
            let solidMarks = try await PDFReadingDocument(data: solid).annotations(1)
            XCTAssertEqual(solidMarks.first?.annotationStroke, persisted(.init(width: 4)), kind)
            XCTAssertEqual(solidMarks.first?.bounds, mark.bounds)
            await editor.undo()
            let undone = await editor.data
            XCTAssertEqual(undone, saved)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("pen-\(kind).pdf"))
            }
        }
    }

    @MainActor func testInvalidStrokeDoesNotReplaceAnnotation() async throws {
        let source = fixture("", annotation: "/Annots [<< /Subtype /Ink /Rect [20 20 60 40] /InkList [[22 24 50 38]] >>]")
        let editor = try PDFEditingDocument(data: source)
        for pen: PDFAnnotationStroke in [.init(width: 0), .init(width: .nan), .init(width: 1, dash: [0]),
                                         .init(width: 1, dash: Array(repeating: 1, count: 33)),
                                         .init(width: 1, end: .openArrow)] {
            var edit = PDFEdit(page: 1, action: .comment(index: 0, text: "Rejected"))
            edit.annotationStroke = pen
            do {
                try await editor.apply([edit], expected: editor.revision)
                XCTFail("Invalid stroke accepted")
            } catch is PDFUnsupported {}
            let unchanged = await editor.data
            XCTAssertEqual(unchanged, source)
        }
    }

    @MainActor func testSolidArrowheadsStaySharpAndFilledAfterMoving() throws {
        PDFMetalDocument.installPageDrawing()
        for double in [false, true] {
            let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
            let page = try XCTUnwrap(doc.page(at: 0))
            let arrow = PDFAnnotation(bounds: CGRect(x: 10, y: 38, width: 76, height: 4), forType: .line)
            arrow.startPoint = CGPoint(x: 0, y: 2)
            arrow.endPoint = CGPoint(x: 76, y: 2)
            arrow.startLineStyle = double ? .closedArrow : .none
            arrow.endLineStyle = .closedArrow
            arrow.color = PDFAnnotationColor(red: 1, green: 0, blue: 0, alpha: 1)
            arrow.interiorColor = PDFAnnotationColor(red: 1, green: 0, blue: 0, alpha: 0.5)
            arrow.opacity = 0.5
            let border = PDFBorder()
            border.lineWidth = 4
            arrow.border = border
            page.addAnnotation(arrow)

            func read(_ data: Data, offset: Int) throws -> PDFDocument {
                let ref = try PDFDocumentRef(data: data)
                let page = try XCTUnwrap(ref.page(at: 1))
                let geometry = try PageGeometry(page, box: .mediaBox)
                let raster = try PDFPageRaster.window(page, geometry: geometry, annotations: .screen,
                    pageToPixels: .identity, width: 96, height: 80, opaque: true)
                func green(_ x: Int, _ y: Int) -> UInt8 {
                    raster.bytes[(79 - y - offset) * raster.bytesPerRow + x * 4 + 1]
                }
                let ink = green(48, 40)
                XCTAssertLessThan(ink, 200)
                XCTAssertEqual(green(64, 40), ink) // The shaft and head share one fill.
                XCTAssertEqual(green(63, 46), ink)
                XCTAssertEqual(green(83, 44), 255) // The tip tapers to a point.
                XCTAssertEqual(green(31, 46), double ? ink : 255)
                return try XCTUnwrap(PDFDocument(data: data))
            }

            let saved = try read(doc.serialized(), offset: 0)
            let moved = try XCTUnwrap(saved.page(at: 0)?.annotations.first)
            XCTAssertEqual(moved.startLineStyle, double ? .closedArrow : .none)
            XCTAssertEqual(moved.endLineStyle, .closedArrow)
            moved.bounds = moved.bounds.offsetBy(dx: 0, dy: 12)
            _ = try read(saved.serialized(), offset: 12)
        }
    }
}
