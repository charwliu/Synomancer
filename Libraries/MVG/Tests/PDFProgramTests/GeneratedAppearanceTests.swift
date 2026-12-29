import CoreGraphics
import Foundation
@testable import PDFRenderer
@testable import PDFViewer
@testable @_spi(PDFRendering) import PDFCore
import XCTest

extension ProgramTests {
    @MainActor func testFlattenedExportPreservesEditableRevision() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        let initial = fixture("", rotation: 90)
        try initial.write(to: file)
        let access = PDFViewerFileAccess(readEdition: { (initial, initial.count) }, write: { baseline, data, _ in
            guard try Data(contentsOf: file) == baseline else { throw PDFUnsupported("changed file") }
            try data.write(to: file, options: .atomic)
        })
        let model = ViewerModel()
        await model.open(file, initial: 1, access: access)
        let original = try XCTUnwrap(model.current)
        model.edit([.init(page: 1, action: .note(at: CGPoint(x: 24, y: 24), text: "Review", color: .red))])
        for _ in 0..<500 where model.operation { try await Task.sleep(for: .milliseconds(10)) }
        let edited = try XCTUnwrap(model.current)
        XCTAssertNotEqual(original.id, edited.id)
        let stale = await model.prepareFlattenedCopy(revision: original.id)
        XCTAssertNil(stale)
        model.note = (1, .zero)
        let draft = await model.prepareFlattenedCopy(revision: edited.id)
        XCTAssertNil(draft)
        model.note = nil
        let result = await model.prepareFlattenedCopy(revision: edited.id)
        let data = try XCTUnwrap(result).data
        let output = file.deletingPathExtension().appendingPathExtension("flattened.pdf")
        try data.write(to: output, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: output) }
        let flattened = try await ViewerRevision.open(output)
        let marks = try await flattened.reader.annotations(1)
        XCTAssertTrue(marks.isEmpty)
        func pixels(_ revision: ViewerRevision) async throws -> Data {
            let image = try await revision.image(1, width: 240)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let before = try await pixels(original)
        let after = try await pixels(edited)
        let exported = try await pixels(flattened)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(after, exported)
        XCTAssertEqual(try Data(contentsOf: file), initial)
        XCTAssertEqual(model.current?.id, edited.id)
        XCTAssertTrue(model.dirty && model.canWrite && edited.canUndo)
        XCTAssertFalse(model.canClose(revision: edited.id, discarding: false))
        await model.save()
        XCTAssertFalse(model.dirty)
        let saved = try await PDFReadingDocument(data: Data(contentsOf: file)).annotations(1)
        XCTAssertEqual(saved.first?.contents, "Review")
    }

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

    @MainActor func testExternalCalloutRebuildsAuthoredAppearance() async throws {
        for (index, angle) in [0, 90, 180, 270].enumerated() {
            let leader = index.isMultiple(of: 2) ? "14 30 23 35 32 35" : "14 30 32 35"
            let end = index.isMultiple(of: 2) ? "ClosedArrow" : "OpenArrow"
            func document(_ extra: String, text: String) -> Data {
                fixture("", rotation: 90, form: "0 0 1 rg 0 0 10 10 re f", annotation: """
                    /Annots [<< /Subtype /FreeText /Contents (\(text)) /Rect [12 15 81 60]
                    /DA (/Cour 9 Tf 1 0 0 rg) /Rotate \(angle) /Q \(index % 3) /C [1 1 0]
                    /BS << /W 1 /S /D /D [3 1] >> /IT /FreeTextCallout /CL [\(leader)]
                    /LE /\(end) /RD [20 2 2 2] \(extra) >>]
                    """)
            }
            func pixels(_ bytes: Data) async throws -> Data {
                let revision = try await ViewerRevision.load(PDFEditingDocument(data: bytes))
                let image = try await revision.image(1, width: 240)
                return try XCTUnwrap(image.dataProvider?.data) as Data
            }
            let initial = document("/AP << /N 5 0 R >>", text: "Old")
            let editor = try PDFEditingDocument(data: initial)
            for text in ["New", "Next"] {
                try await editor.apply([.init(page: 1, action: .comment(index: 0, text: text))], expected: editor.revision)
                let saved = await editor.data
                let actual = try await pixels(saved)
                let expected = try await pixels(document("", text: text))
                XCTAssertEqual(actual, expected)
                let red = stride(from: 0, to: actual.count, by: 4).filter { actual[$0 + 2] > 200 && actual[$0 + 1] < 90 }
                XCTAssertGreaterThan(red.count, 30)
                let marks = try await PDFReadingDocument(data: saved).annotations(1)
                XCTAssertEqual(marks.first?.contents, text)
            }
        }
    }

    @MainActor func testNewBodyParagraphIsNotAFreeTextAnnotation() {
        let editor = ViewerTextEditing()
        let paragraph = PDFViewerParagraph(text: "", frame: nil, font: nil, size: 13, color: nil) {
            data, _, _, _, _, _, _ in data
        }
        let page = CGSize(width: 600, height: 800)
        editor.begin(page: 1, size: page, at: .zero, end: .zero, callout: false, paragraph: paragraph)
        editor.text = "增加新的文字"
        editor.bodyMode = false
        XCTAssertTrue(editor.bodyMode)
        XCTAssertNotNil(editor.draft?.paragraph)
        editor.cancel()
        editor.begin(page: 1, size: page, at: .zero, end: .zero, callout: false)
        XCTAssertFalse(editor.bodyMode)
        XCTAssertNil(editor.draft?.paragraph)
    }

    @MainActor func testImportedFreeTextDefaultStyleSurvivesTextToolEdit() async throws {
        let text = "这是一条文字批注。"
        let data = fixture("", annotation: """
            /Annots [<< /Subtype /FreeText /Rect [10 10 130 25] /Contents \(try stringToken(text))
            /DA (/C1 12 Tf 0 g) /DS (font-family: 'PingFangSC-Regular'; font-size: 10pt)
            /C [0 1 0] /BS << /W 0 >> /Q 1 >>]
            """, pageBoxes: "/MediaBox [0 0 150 80]")
        let editor = try PDFEditingDocument(data: data)
        let items = try await PDFReadingDocument(data: data).annotations(1)
        let mark = try XCTUnwrap(items.first)
        let style = try XCTUnwrap(mark.textStyle)
        XCTAssertEqual(style.font, "PingFangSC-Regular")
        XCTAssertEqual(style.size, 10)
        XCTAssertEqual(style.alignment, 1)
        XCTAssertEqual(style.paper.color, PDFInkColor(red: 0, green: 1, blue: 0))
        let frame = try XCTUnwrap(mark.textFrame)
        let replacement = "修改后的文字批注。"
        var edit = PDFEdit(page: 1, action: .comment(index: mark.id, text: replacement))
        edit.textReplacement = .styledText(in: frame, text: replacement, style: style)
        try await editor.apply([edit], expected: editor.revision)
        let saved = await editor.data
        let result = try await PDFReadingDocument(data: saved).annotations(1)
        let updated = try XCTUnwrap(result.first)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(updated.contents, replacement)
        XCTAssertEqual(updated.textFrame, frame)
        XCTAssertEqual(updated.textStyle?.font, style.font)
        XCTAssertEqual(updated.textStyle?.alignment, style.alignment)
        XCTAssertEqual(updated.textStyle?.ink.color, style.ink.color)
        XCTAssertEqual(updated.textStyle?.paper.color, style.paper.color)
    }

    @MainActor func testExternalRichTextIsNeverSilentlyFlattened() async throws {
        let original = fixture("", form: "0 0 1 rg 0 0 10 10 re f", annotation: """
            /Annots [<< /Subtype /FreeText /Contents (Old) /Rect [12 15 81 60]
            /RC (rich) /AP << /N 5 0 R >> >>]
            """)
        let editor = try PDFEditingDocument(data: original)
        do {
            try await editor.apply([.init(page: 1, action: .comment(index: 0, text: "New"))], expected: editor.revision)
            XCTFail("Unexpected rich text conversion")
        } catch is PDFUnsupported {}
        let unchanged = await editor.data
        XCTAssertEqual(unchanged, original)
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

    @MainActor func testMissingWidgetAppearances() async throws {
        let data = fixture("", rotation: 90, annotation: "/Annots [10 0 R 12 0 R]",
            catalog: "/AcroForm << /Fields [11 0 R 12 0 R] /DA (/F 0 Tf 1 0 0 rg) /DR << /Font << /F 6 0 R >> >> >>",
            extraObjects: [
                "<< /Subtype /Widget /Parent 11 0 R /F 4 /Rect [10 40 86 68] /MK << /BC [0] /BG [1 1 0] >> >>",
                "<< /FT /Tx /T (label) /Q 2 /V (Old) /MaxLen 6 /Kids [10 0 R] >>",
                "<< /Subtype /Widget /FT /Btn /T (flag) /F 4 /V /Accept /Rect [10 12 30 32] >>"
            ])
        func pixels(_ data: Data) async throws -> Data {
            let revision = try await ViewerRevision.load(PDFEditingDocument(data: data))
            let image = try await revision.image(1, width: 120)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }
        let editor = try PDFEditingDocument(data: data)
        let original = try await pixels(data)
        let printed = try await pixels(vectorPrintSource(data))
        XCTAssertEqual(original, printed)
        try await editor.apply([.init(page: 1, action: .setText(index: 0, value: "Old")),
                                .init(page: 1, action: .setChecked(index: 1, value: true))], expected: editor.revision)
        let first = await editor.data
        let materialized = try await pixels(first)
        XCTAssertEqual(materialized, original)
        let syntax = String(decoding: first.dropFirst(data.count), as: UTF8.self)
        XCTAssertTrue(syntax.contains("1.000000 0.000000 0.000000 rg"))
        XCTAssertTrue(syntax.contains("1.000000 1.000000 0.000000 rg"))
        try await editor.apply([.init(page: 1, action: .setChecked(index: 1, value: false))], expected: editor.revision)
        let unchecked = try await pixels(editor.data)
        XCTAssertNotEqual(unchecked, original)
        try await editor.apply([.init(page: 1, action: .setText(index: 0, value: "表单")),
                                .init(page: 1, action: .setChecked(index: 1, value: true))], expected: editor.revision)
        let saved = await editor.data
        let fields = try await PDFReadingDocument(data: saved).annotations(1)
        XCTAssertEqual(fields.map { $0.field?.value }, ["表单", "Accept"])
        let visible = try await pixels(saved)
        XCTAssertNotEqual(original, visible)
        let printAfter = try await pixels(vectorPrintSource(saved))
        XCTAssertEqual(visible, printAfter)
        await editor.undo()
        let undone = try await pixels(editor.data)
        XCTAssertEqual(undone, unchecked)
        await editor.redo()
        let restored = await editor.data
        XCTAssertEqual(restored, saved)
        if let output = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
            try await editor.save(to: URL(fileURLWithPath: output).appendingPathComponent("generated-widget.pdf"),
                                  expected: editor.revision)
        }
        do {
            try await editor.apply([.init(page: 1, action: .setText(index: 0, value: "toolong"))], expected: editor.revision)
            XCTFail("Ignored inherited MaxLen")
        } catch {}
        let unchanged = await editor.data
        XCTAssertEqual(unchanged, saved)
    }

    @MainActor func testProtectedWidgets() async throws {
        for flags in [8192, 1] {
            let data = fixture("", annotation: "/Annots [10 0 R]", catalog: "/AcroForm << /Fields [11 0 R] >>",
                extraObjects: [
                    "<< /Subtype /Widget /F 4 /Rect [10 40 86 68] /Contents (secret) /Parent 11 0 R >>",
                    "<< /FT /Tx /T (label) /V (secret) /Ff \(flags) /Kids [10 0 R] >>"
                ])
            let item = try await PDFReadingDocument(data: data).annotations(1)[0]
            let pageProgram = try program(data)
            if flags == 8192 {
                XCTAssertNil(item.field?.value)
                XCTAssertNil(item.contents)
                let blank = try program(fixture("", annotation:
                    "/Annots [<< /Subtype /Widget /FT /Tx /Rect [10 40 86 68] >>]"))
                XCTAssertEqual(pageProgram.commands.count, blank.commands.count)
            } else {
                XCTAssertEqual(item.field?.readOnly, true)
                XCTAssertEqual(item.field?.value, "secret")
            }
            let editor = try PDFEditingDocument(data: data)
            do {
                try await editor.apply([.init(page: 1, action: .setText(index: 0, value: "x"))], expected: editor.revision)
                XCTFail("Edited protected widget")
            } catch {}
            let original = await editor.data
            XCTAssertEqual(original, data)
        }
    }
}
