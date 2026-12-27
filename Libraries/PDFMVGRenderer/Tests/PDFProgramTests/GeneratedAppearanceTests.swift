import CoreGraphics
import Foundation
@testable import PDFMVGRenderer
@testable import PDFPageProgram
import XCTest

extension ProgramTests {
    @MainActor func testImportedGeometryWithoutAppearances() async throws {
        let entries = [
            "/Square /Rect [14 16 60 50] /C [1 0 0] /IC [0 1 0] /BS << /W 2 /S /D /D [3 2] >>",
            "/Circle /Rect [14 16 60 50] /C [1 0 0] /RD [3 2 1 1] /IC [0.4]",
            "/Polygon /Rect [14 16 60 50] /Vertices [18 20 45 45 55 26] /C [0 1 1 0] /IC [0 0 1]",
            "/PolyLine /Rect [14 16 60 50] /Vertices [18 20 45 45 55 26] /Border [0 0 2 [2 2]]",
            "/Line /Rect [14 16 60 50] /L [18 20 55 42] /LE [/OpenArrow /ClosedArrow] /C [1 0 0] /IC [1 1 0]",
            "/Ink /Rect [14 16 60 50] /InkList [[18 20 45 45 55 26] [20 36 33 35]] /C [0 0 1] /CA 0.6",
            "/Text /Rect [20 28 40 48] /Contents (Memo)",
            "/Highlight /Rect [14 16 60 50] /QuadPoints [16 40 56 40 16 20 56 20] /C [1 1 0] /CA 0.4",
            "/Underline /Rect [14 16 60 50] /QuadPoints [16 20 56 20 56 40 16 40]",
            "/StrikeOut /Rect [14 16 60 50] /QuadPoints [16 40 56 40 16 20 56 20]",
            "/Squiggly /Rect [14 16 60 50] /QuadPoints [16 40 56 40 16 20 56 20]"
        ]
        for (i, item) in entries.enumerated() {
            let rotation = i % 4 * 90
            let data = fixture("", rotation: rotation, annotation: "/Annots [<< /Subtype \(item) /F 4 >>]")
            let editor = try PDFEditingDocument(data: data)
            let old = try await ViewerRevision.load(editor)
            func pixels(_ revision: ViewerRevision) async throws -> Data {
                let image = try await revision.image(1, width: revision.sizes[0].width * 2)
                return try XCTUnwrap(image.dataProvider?.data) as Data
            }
            let visible = try await pixels(old)
            let blank = try await ViewerRevision.load(PDFEditingDocument(data: fixture("", rotation: rotation)))
            let background = try await pixels(blank)
            XCTAssertNotEqual(visible, background, item)
            let flattened = try await ViewerRevision.load(PDFEditingDocument(data: old.printSource()))
            let printPixels = try await pixels(flattened)
            XCTAssertEqual(visible, printPixels, item)
            try await editor.apply([.init(page: 1, action: .comment(index: 0, text: "复核"))], expected: editor.revision)
            let saved = await editor.data
            XCTAssertTrue(saved.starts(with: data))
            if let output = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                let url = URL(fileURLWithPath: output).appendingPathComponent("appearance-\(i).pdf")
                try await editor.save(to: url, expected: editor.revision)
                XCTAssertEqual(try Data(contentsOf: url), saved)
            }
            let reopened = try await ViewerRevision.load(PDFEditingDocument(data: saved))
            let replay = try await pixels(reopened)
            XCTAssertEqual(replay, visible, item)
            let original = try await old.reader.annotations(1)
            try await editor.apply([.init(page: 1, action: .move(index: 0, by: CGSize(width: 2, height: 3)))],
                                   expected: editor.revision)
            let moved = try await ViewerRevision.load(editor)
            let after = try await moved.reader.annotations(1)
            XCTAssertEqual(after.first?.contents, "复核")
            XCTAssertEqual(after.first?.bounds, original[0].bounds.offsetBy(dx: 2, dy: 3))
            let movedPixels = try await pixels(moved)
            XCTAssertNotEqual(movedPixels, visible, item)
            let direct = try PDFEditingDocument(data: data)
            try await direct.apply([.init(page: 1, action: .move(index: 0, by: CGSize(width: 2, height: 3)))],
                                   expected: direct.revision)
            let firstMove = try await pixels(ViewerRevision.load(direct))
            XCTAssertEqual(firstMove, movedPixels, item)
            let document = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: saved as CFData)!))
            let page = try XCTUnwrap(document.page(at: 1))
            let array = try XCTUnwrap(list(try XCTUnwrap(page.dictionary), "Annots"))
            var entry: Dict?
            XCTAssertTrue(CGPDFArrayGetDictionary(array, 0, &entry))
            let ap = try XCTUnwrap(dict(try XCTUnwrap(entry), "AP"))
            XCTAssertNotNil(stream(ap, "N"), item)
        }
    }

    @MainActor func testImportedFreeTextUsesOutlinesAndPreservesStyle() async throws {
        let data = fixture("", annotation: """
            /Annots [<< /Subtype /FreeText /F 4 /Rect [12 20 80 59] /Contents <FEFF4E2D6587>
            /DA (/Helv 12 Tf 1 0 0 rg) /Border [0 0 0] >>]
            """)
        let editor = try PDFEditingDocument(data: data)
        for value in ["中文", "批注", "第三次"] {
            if value != "中文" {
                try await editor.apply([.init(page: 1, action: .comment(index: 0, text: value))], expected: editor.revision)
            }
            let revision = try await ViewerRevision.load(editor)
            let items = try await revision.reader.annotations(1)
            XCTAssertEqual(items.first?.contents, value)
            let image = try await revision.image(1, width: 160)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            let red = stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0 + 2] > 200 && bytes[$0 + 1] < 90 }
            XCTAssertGreaterThan(red.count, 30)
        }
    }

    @MainActor func testCreateSquigglyFromText() async throws {
        let data = fixture("BT /F 12 Tf 18 42 Td (AB) Tj ET", rotation: 90, baseFont: "Helvetica")
        let editor = try PDFEditingDocument(data: data)
        let page = try await PDFReadingDocument(data: data).text(1)
        let quads = page.clusters.flatMap(\.quads)
        XCTAssertFalse(quads.isEmpty)
        try await editor.apply([.init(page: 1, action: .markup(.squiggly, quads: quads, color: .red))],
                               expected: editor.revision)
        let revision = try await ViewerRevision.load(editor)
        let items = try await revision.reader.annotations(1)
        XCTAssertEqual(items.map(\.kind), ["Squiggly"])
        let image = try await revision.image(1, width: 180)
        let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
        XCTAssertTrue(stride(from: 0, to: bytes.count, by: 4).contains { bytes[$0 + 2] > 160 && bytes[$0 + 1] < 100 })
    }

    func testRejectInvalidGeometryAndPreserveHiddenAnnotations() throws {
        for item in [
            "/Subtype /Polygon /Vertices [10 20 30 40]", "/Subtype /Ink /InkList [[1 2 3]]",
            "/Subtype /Highlight /QuadPoints [12 13 14 15]", "/Subtype /Square /AP << /N 42 >>",
            "/Subtype /Square /C [2 0 0]", "/Subtype /FreeText /DA (1 0 0 rg 2 3 m) /Contents (X)"
        ] {
            XCTAssertThrowsError(try program(fixture("", annotation: "/Annots [<< /Rect [10 12 50 50] \(item) >>]")))
            _ = try program(fixture("", annotation: "/Annots [<< /F 2 /Rect [10 12 50 50] \(item) >>]"))
        }
    }
}
