import CoreGraphics
import Foundation
@testable import PDFRenderer
@testable import PDFViewer
@testable @_spi(PDFRendering) import PDFCore
import XCTest

extension ProgramTests {
    private func invoice(extra: String = "", order: String = "12 0 R 13 0 R") -> Data {
        let numeric = #"AFNumber_Keystroke\(2, 0, 0, 0, "", true\);"#
        let total = #"event.value = this.getField\('Amount'\).value * 2;"#
        let tax = #"event.value = \(this.getField\('Total'\).value * 0.05\).toFixed\(2\);"#
        return fixture("", annotation: "/Annots [11 0 R 12 0 R 13 0 R]",
            catalog: "/AcroForm << /Fields [10 0 R 12 0 R 13 0 R] /CO [\(order)] /DA (/Helv 10 Tf 0 g) >>",
            extraObjects: [
                "<< /FT /Tx /T (Amount) /V (0) /Kids [11 0 R] /AA << /K << /S /JavaScript /JS (\(numeric)) >> \(extra) >> >>",
                "<< /Subtype /Widget /Parent 10 0 R /Rect [10 50 85 68] /F 4 >>",
                "<< /Subtype /Widget /FT /Tx /T (Total) /V (0) /Ff 1 /Rect [10 30 85 48] /F 4 /AA << /C << /S /JavaScript /JS (\(total)) >> >> >>",
                "<< /Subtype /Widget /FT /Tx /T (Tax) /V (0.00) /Rect [10 10 85 28] /F 4 /AA << /C << /S /JavaScript /JS (\(tax)) >> >> >>"
            ])
    }

    @MainActor func testCalculationTransaction() async throws {
        let source = invoice()
        let editor = try PDFEditingDocument(data: source)
        let initial = try await editor.formSnapshot()
        XCTAssertEqual(initial.writable, ["Amount"])
        XCTAssertFalse(initial.canRotate)
        XCTAssertThrowsError(try initial.edits(["Amount": "1.234"]))
        XCTAssertThrowsError(try initial.edits(["Tax": "0"]))
        for action in [PDFPageEdit.setText(index: 2, value: "0"), .setText(index: 0, value: "2.345"),
                       .rotate(quarterTurns: 1), .remove(index: 0)] {
            do {
                try await editor.apply([.init(page: 1, action: action)], expected: editor.revision)
                XCTFail("Unsafe calculated form edit")
            } catch {}
        }
        let unchanged = await editor.data
        XCTAssertEqual(unchanged, source)
        try await editor.apply(initial.edits(["Amount": "12.50"]), expected: editor.revision)
        let changed = await editor.data
        XCTAssertTrue(changed.starts(with: source))
        let reopened = try PDFEditingDocument(data: changed)
        let first = try await reopened.formSnapshot()
        XCTAssertEqual(first.values, ["Amount": "12.50", "Total": "25", "Tax": "1.25"])
        let revision = try await ViewerRevision.load(reopened)
        XCTAssertFalse(revision.canEditPages)
        let screen = try await revision.image(1, width: 160)
        let printJob = try await PDFMetalDocument(data: revision.printSource())
        let printed = try await printJob.pageImage(page: 1, width: 160, size: revision.sizes[0], annotations: .screen)
        XCTAssertEqual(try XCTUnwrap(screen.dataProvider?.data) as Data, try XCTUnwrap(printed.dataProvider?.data) as Data)
        try await reopened.apply(first.edits(["Amount": "32"]), expected: reopened.revision)
        let second = try await PDFEditingDocument(data: reopened.data).formSnapshot()
        XCTAssertEqual(second.values["Tax"], "3.20")
        await reopened.undo()
        let before = await reopened.data
        XCTAssertEqual(before, changed)
        await reopened.redo()
        let after = try await reopened.formSnapshot()
        XCTAssertEqual(after.values, second.values)
        if let output = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try await reopened.save(to: URL(fileURLWithPath: output).appendingPathComponent("invoice.pdf"),
                                    expected: reopened.revision)
        }
    }

    func testUnrecognizedCalculationRemainsReadOnly() {
        for source in [invoice(extra: "/F << /S /JavaScript /JS (unsupported) >>"),
                       invoice(order: "12 0 R"), invoice(order: "12 0 R 12 0 R")] {
            XCTAssertThrowsError(try PDFEditingDocument(data: source)) { XCTAssertTrue($0 is PDFReadOnly) }
        }
    }
}
