import CoreGraphics
import Foundation
import PDFCatalogCore
@testable import PDFRenderer
@testable import PDFViewer
@testable @_spi(PDFRendering) import PDFCore
import XCTest

extension ProgramTests {
    func testJournalRotationPreservesOriginalRevisionAndRejectsBadRequests() throws {
        let bytes = fixture("0 0 1 rg 15 15 5 5 re f")
        let rotated = try PDFEditingDocument.rotating(bytes, pages: [1], quarterTurns: -1)
        XCTAssertTrue(rotated.starts(with: bytes))
        let original = try PDFReadingSnapshot(data: bytes).geometry(1)
        let result = try PDFReadingSnapshot(data: rotated).geometry(1)
        XCTAssertEqual(result.rotation, (original.rotation + 270) % 360)
        XCTAssertEqual(result.userBounds, original.userBounds)
        let restored = try PDFEditingDocument.rotating(rotated, pages: [1], quarterTurns: 1)
        XCTAssertTrue(restored.starts(with: rotated))
        XCTAssertEqual(try PDFReadingSnapshot(data: restored).geometry(1).rotation, original.rotation)
        for pages in [[], [0], [2], [1, 1]] {
            XCTAssertThrowsError(try PDFEditingDocument.rotating(bytes, pages: pages, quarterTurns: 1))
        }
        XCTAssertThrowsError(try PDFEditingDocument.rotating(bytes, pages: [1], quarterTurns: 0))
    }

    func testNullXFALeavesOrdinaryAcroFormsEditable() throws {
        let widget = "<< /Subtype /Widget /FT /Tx /T (Response) /Rect [10 40 86 68] >>"
        for xfa in ["null", "11 0 R", "99 0 R"] {
            let data = fixture("", annotation: "/Annots [10 0 R]",
                               catalog: "/AcroForm << /Fields [10 0 R] /XFA \(xfa) /CO [] >>",
                               extraObjects: [widget, "null"])
            let inspection = try PDFCatalogInspection(PDFDocumentRef(data: data))
            XCTAssertEqual(inspection.allowsEditing, xfa != "99 0 R", xfa)
            XCTAssertFalse(inspection.hasLibraryAnnotations, xfa)
            XCTAssertFalse(inspection.linksOnly, xfa)
        }
    }

    @MainActor func testProtectedFormsRemainReadableAndPrintable() async throws {
        let field = "<< /FT /Tx /T (first) /V (visible) /Subtype /Widget /Rect [10 40 86 68] /F 4 >>"
        let second = "<< /FT /Tx /T (other) /AA << /C << /S /JavaScript /JS () >> >> >>"
        let hidden = "<< /FT /Sig /T (signature) >>"
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let cases = [
            ("/AcroForm << /Fields [10 0 R 11 0 R] >>", [field, second]),
            ("/AcroForm << /Fields [10 0 R 11 0 R] >>", [field, hidden]),
            ("/AcroForm << /Fields [10 0 R] /CO [10 0 R] >>", [field]),
            ("/AcroForm << /Fields [10 0 R] /SigFlags 1 >>", [field]),
            ("/AcroForm << /Fields [10 0 R] /XFA (data) >>", [field]),
            ("/AcroForm << /Fields [11 0 R] >>", [field, "<< /Kids [11 0 R] >>"]),
            ("/OpenAction << /S /Named /Next [<< /S /ImportData >>] >>", [field]),
            ("/OpenAction 11 0 R", [field, "<< /S /Named /Next 11 0 R >>"]),
            ("/Names << /JavaScript << /Names [] >> >>", [field]),
            ("/Perms << >>", [field])
        ]
        for (catalog, objects) in cases {
            let bytes = fixture("0 0 1 rg 15 15 5 5 re f", annotation: "/Annots [10 0 R]",
                                catalog: catalog, extraObjects: objects)
            XCTAssertThrowsError(try PDFEditingDocument.rotating(bytes, pages: [1], quarterTurns: 1), catalog)
            XCTAssertThrowsError(try PDFEditingDocument(data: bytes), catalog) { error in
                XCTAssertTrue(error is PDFReadOnly, catalog)
            }
            try bytes.write(to: url)
            let opened = try await ViewerRevision.open(url)
            XCTAssertNil(opened.editor, catalog)
            let items = try await opened.reader.annotations(1)
            XCTAssertEqual(items.first?.field?.value, "visible")
            let printData = try await opened.printSource()
            let source = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: printData as CFData)!))
            XCTAssertEqual(source.numberOfPages, 1)
            XCTAssertNil(source.catalog.flatMap { dict($0, "AcroForm") })
            XCTAssertNil(source.page(at: 1)?.dictionary.flatMap { list($0, "Annots") })
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    @MainActor func testOrphanWidgetProtectionAndMixedMarks() async throws {
        let widget = "<< /Subtype /Widget /Parent 11 0 R /Rect [10 40 86 68] >>"
        for field in ["<< /FT /Sig >>", "<< /FT /Tx /A << /S /SubmitForm >> >>",
                      "<< /FT /Tx /Parent 11 0 R >>", "<< /V << /ByteRange [0 2 3 4] >> >>"] {
            let data = fixture("", annotation: "/Annots [10 0 R]", extraObjects: [widget, field])
            XCTAssertThrowsError(try PDFEditingDocument(data: data)) { XCTAssertTrue($0 is PDFReadOnly) }
        }
        let data = fixture("", annotation: "/Annots [10 0 R << /Subtype /Text /Rect [12 12 28 28] /Contents (old) >>]",
                           catalog: "/AcroForm << /Fields [11 0 R] >>",
                           extraObjects: [widget, "<< /FT /Tx /T (first) /Kids [10 0 R] >>"])
        let editor = try PDFEditingDocument(data: data)
        try await editor.apply([.init(page: 1, action: .setText(index: 0, value: "new")),
                                .init(page: 1, action: .comment(index: 1, text: "note"))], expected: editor.revision)
        let items = try await PDFReadingDocument(data: editor.data).annotations(1)
        XCTAssertEqual(items.first?.field?.value, "new")
        XCTAssertEqual(items.last?.contents, "note")
    }
}
