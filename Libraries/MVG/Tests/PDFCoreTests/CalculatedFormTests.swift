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

    func testStoredCalculationStreamAndRejectedAction() throws {
        let formula = "event.value = this.getField('Amount').value * 2;"
        let hex = formula.utf8.map { String(format: "%02X", $0) }.joined() + ">"
        func source(_ extra: String) -> Data {
            fixture("", annotation: "/Annots [10 0 R 11 0 R]",
                catalog: "/AcroForm << /Fields [10 0 R 11 0 R] /CO [11 0 R] >>",
                extraObjects: [
                    "<< /Subtype /Widget /FT /Tx /T (Amount) /V (2) /Rect [10 10 40 20] >>",
                    "<< /Subtype /Widget /FT /Tx /T (Total) /Rect [10 30 40 40] /AA << /C << /S /JavaScript /JS 12 0 R \(extra) >> >> >>",
                    "<< /Filter /ASCIIHexDecode /Length \(hex.utf8.count) >>\nstream\n\(hex)\nendstream"
                ])
        }
        for extra in ["", "/Next 11 0 R"] {
            let snapshot = try PDFReadingSnapshot(data: source(extra))
            let access = try snapshot.editAccess()
            XCTAssertFalse(access.allowsEditing)
            if extra.isEmpty {
                let plan = try XCTUnwrap(access.calculation)
                XCTAssertEqual(plan.results(for: ["Amount": "4"])?["Total"], "8")
            } else {
                XCTAssertNil(access.calculation)
            }
            XCTAssertNotNil(snapshot.documentRef)
        }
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

    @MainActor func testSharedCalculationWidgets() async throws {
        func shared(_ extra: String = "", second: String = "17 0 R 14 0 R",
                    inputs: String = "14 0 R 13 0 R", output: String = "") -> Data {
            let numeric = #"AFNumber_Keystroke\(2, 0, 0, 0, "", true\);"#
            let total = #"event.value = this.getField\('Amount'\).value * 2;"#
            let tax = #"event.value = \(this.getField\('Total'\).value * 0.05\).toFixed\(2\);"#
            return fixture("", annotation: "/Annots [13 0 R 16 0 R 18 0 R]", second: "",
                secondAnnotation: "/Annots [\(second)]",
                catalog: "/AcroForm << /Fields [12 0 R 15 0 R 18 0 R] /CO [15 0 R 18 0 R] /DA (/Helv 10 Tf 0 g) >>",
                extraObjects: [
                    "<< /FT /Tx /T (Amount) /V (0) /Kids [\(inputs)] /AA << /K << /S /JavaScript /JS (\(numeric)) >> >> >>",
                    "<< /Subtype /Widget /Parent 12 0 R /P 3 0 R /Rect [10 50 85 68] >>",
                    "<< /Subtype /Widget /Parent 12 0 R /P 10 0 R /Rect [8 45 88 70] /Q 2 \(extra) >>",
                    "<< /FT /Tx /T (Total) /Ff 1 /V (0) /Kids [16 0 R 17 0 R] /AA << /C << /S /JavaScript /JS (\(total)) >> >> >>",
                    "<< /Subtype /Widget /Parent 15 0 R /P 3 0 R /Rect [10 30 85 48] >>",
                    "<< /Subtype /Widget /Parent 15 0 R /P 10 0 R /Rect [8 10 88 35] /Q 1 \(output) >>",
                    "<< /Subtype /Widget /FT /Tx /T (Tax) /V (0.00) /Rect [10 10 85 28] /AA << /C << /S /JavaScript /JS (\(tax)) >> >> >>"
                ])
        }
        let source = shared()
        let editor = try PDFEditingDocument(data: source)
        let initial = try await editor.formSnapshot()
        XCTAssertEqual(initial.writable, ["Amount"])
        XCTAssertEqual(initial.values.count, 3)
        let first = try initial.edits(["Amount": "9"])
        XCTAssertEqual(first.first?.page, 1)
        let input = PDFEdit(page: 2, action: .setText(index: 1, value: "12.50"))
        let original = await editor.revision
        for commands in [[input] + first, [.init(page: 2, action: .setText(index: 0, value: "3"))],
                         [.init(page: 2, action: .setText(index: 1, value: "1.234"))]] {
            do {
                try await editor.apply(commands, expected: original)
                XCTFail("invalid shared calculation")
            } catch {}
        }
        let before = await editor.data
        XCTAssertEqual(before, source)
        try await editor.apply([input], expected: original)
        let saved = await editor.data
        let reopened = try PDFEditingDocument(data: saved)
        let snapshot = try await reopened.formSnapshot()
        XCTAssertEqual(snapshot.values, ["Amount": "12.50", "Total": "25", "Tax": "1.25"])
        let reader = try PDFReadingDocument(data: saved)
        let a = try await reader.annotations(1)
        let b = try await reader.annotations(2)
        XCTAssertEqual(a.map { $0.field?.value }, ["12.50", "25", "1.25"])
        XCTAssertEqual(b.map { $0.field?.value }, ["25", "12.50"])
        try await reopened.apply(snapshot.edits(["Amount": "32"]), expected: reopened.revision)
        let changed = await reopened.data
        let latest = try await PDFEditingDocument(data: changed).formSnapshot()
        XCTAssertEqual(latest.values, ["Amount": "32", "Total": "64", "Tax": "3.20"])
        await reopened.undo()
        let undone = await reopened.data
        XCTAssertEqual(undone, saved)
        await reopened.redo()
        let redone = await reopened.data
        XCTAssertEqual(redone, changed)
        if let output = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try changed.write(to: URL(fileURLWithPath: output).appendingPathComponent("shared-calculated.pdf"))
        }
        for bad in [shared("/F 128"), shared("/V (other)"), shared("/AA << >>"), shared(second: "17 0 R"),
                    shared(second: "17 0 R 14 0 R 14 0 R"), shared(inputs: "13 0 R 13 0 R"),
                    shared(output: "/A << /S /JavaScript /JS (unsupported) >>")] {
            XCTAssertThrowsError(try PDFEditingDocument(data: bad)) { XCTAssertTrue($0 is PDFReadOnly) }
        }
        let short = shared(output: "/MaxLen 1")
        let constrained = try PDFEditingDocument(data: short)
        do {
            try await constrained.apply([input], expected: constrained.revision)
            XCTFail("derived value did not fit second widget")
        } catch {}
        let unchanged = await constrained.data
        XCTAssertEqual(unchanged, short)
    }

    func testUnrecognizedCalculationRemainsReadOnly() {
        for source in [invoice(extra: "/F << /S /JavaScript /JS (unsupported) >>"),
                       invoice(order: "12 0 R"), invoice(order: "12 0 R 12 0 R")] {
            XCTAssertThrowsError(try PDFEditingDocument(data: source)) { XCTAssertTrue($0 is PDFReadOnly) }
        }
    }
}
