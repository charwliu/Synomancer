import CoreGraphics
import Foundation
@testable @_spi(PDFRendering) import PDFCore
@testable import PDFRenderer
import XCTest

final class NoteIconTests: XCTestCase {
    @MainActor private func pixels(_ data: Data, mode: AnnotationMode = .screen) async throws -> Data {
        let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320,
            size: CGSize(width: 80, height: 60), annotations: mode)
        return try XCTUnwrap(image.dataProvider?.data) as Data
    }

    @MainActor func testAllNoteIconsHaveDistinctReopenableAppearances() async throws {
        let names: [PDFAnnotationTextIconType] = [.comment, .key, .note, .help, .newParagraph, .paragraph, .insert]
        let rect = CGRect(x: 20, y: 22, width: 24, height: 20)
        var seen = Set<Data>()
        for (index, name) in names.enumerated() {
            let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
            let page = try XCTUnwrap(doc.page(at: 0))
            let mark = PDFAnnotation(bounds: rect, forType: .text, withProperties: [PDFAnnotationKey.iconName: name])
            XCTAssertEqual(mark.iconType.rawValue, index)
            mark.contents = "Note \(index)"
            mark.color = PDFAnnotationColor(red: 1, green: 1, blue: 0, alpha: 1)
            page.addAnnotation(mark)
            let saved = try doc.serialized()
            let reopened = try XCTUnwrap(PDFDocument(data: saved)?.page(at: 0)?.annotations.first)
            XCTAssertEqual(reopened.iconType, mark.iconType)
            let source = fixture("", annotation: """
                /Annots [<< /Subtype /Text /Name \(name.rawValue) /Rect [20 22 44 42] /C [1 1 0] /F 4 >>]
                """)
            let generated = try await pixels(source)
            let rendered = try await pixels(saved)
            let printed = try await pixels(saved, mode: .print)
            XCTAssertEqual(rendered, generated, name.rawValue)
            XCTAssertEqual(rendered, printed)
            XCTAssertTrue(seen.insert(rendered).inserted)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("note-icon-\(index).pdf"))
            }
        }
    }

    @MainActor func testNoteIconUpdateAndMetadata() async throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
        let note = PDFAnnotation(bounds: CGRect(x: 20, y: 22, width: 16, height: 16), forType: .text, withProperties: nil)
        XCTAssertEqual(note.iconType, .note)
        note.contents = "First"
        note.userName = "Reviewer"
        note.shouldPrint = false
        doc.page(at: 0)?.addAnnotation(note)
        let source = try doc.serialized()
        let first = try await PDFReadingDocument(data: source).annotations(1)
        let edited = try XCTUnwrap(PDFDocument(data: source))
        let mark = try XCTUnwrap(edited.page(at: 0)?.annotations.first)
        mark.iconType = .help
        mark.bounds.origin.x += 4
        mark.contents = "Changed"
        let saved = try edited.serialized()
        let items = try await PDFReadingDocument(data: saved).annotations(1)
        XCTAssertNotNil(first.first?.identifier)
        XCTAssertEqual(items.first?.identifier, first.first?.identifier)
        XCTAssertEqual(items.first?.noteIcon, .help)
        XCTAssertEqual(items.first?.author, "Reviewer")
        let reopened = try XCTUnwrap(PDFDocument(data: saved))
        let changed = try XCTUnwrap(reopened.page(at: 0)?.annotations.first)
        XCTAssertFalse(changed.shouldPrint)
        XCTAssertEqual(changed.contents, "Changed")
        XCTAssertEqual(changed.bounds, mark.bounds)
        changed.color = PDFAnnotationColor(red: 0, green: 1, blue: 0, alpha: 0.5)
        changed.bounds.size.width += 6
        changed.iconType = .key
        let resized = try reopened.serialized()
        let result = try XCTUnwrap(PDFDocument(data: resized)?.page(at: 0)?.annotations.first)
        XCTAssertEqual(result.iconType, .key)
        XCTAssertEqual(result.bounds, changed.bounds)
        XCTAssertEqual(result.color.cgColor.alpha, 0.5, accuracy: 0.001)
        let before = try await pixels(saved)
        let after = try await pixels(resized)
        XCTAssertNotEqual(before, after)
    }

    @MainActor func testViewerNoteIconAndCustomAppearance() async throws {
        let editor = try PDFEditingDocument(data: fixture(""))
        var insert = PDFEdit(page: 1, action: .note(at: CGPoint(x: 24, y: 24), text: "A", color: .yellow))
        insert.noteIcon = .insert
        try await editor.apply([insert], expected: editor.revision)
        let initial = await editor.data
        XCTAssertEqual(PDFDocument(data: initial)?.page(at: 0)?.annotations.first?.iconType, .insert)
        var update = PDFEdit(page: 1, action: .comment(index: 0, text: "B"))
        update.noteIcon = .comment
        try await editor.apply([update], expected: editor.revision)
        let updated = await editor.data
        XCTAssertEqual(PDFDocument(data: updated)?.page(at: 0)?.annotations.first?.iconType, .comment)
        let before = try await pixels(initial)
        let after = try await pixels(updated)
        XCTAssertNotEqual(before, after)

        let custom = fixture("", form: "1 0 0 rg 0 0 10 10 re f", annotation: """
            /Annots [<< /Subtype /Text /Name /Vendor /Rect [20 22 44 42] /AP << /N 5 0 R >> >>]
            """)
        let imported = try XCTUnwrap(PDFDocument(data: custom))
        let annotation = try XCTUnwrap(imported.page(at: 0)?.annotations.first)
        annotation.contents = "Keep artwork"
        let preserved = try imported.serialized()
        let originalPixels = try await pixels(custom)
        let savedPixels = try await pixels(preserved)
        XCTAssertEqual(savedPixels, originalPixels)
        let items = try await PDFReadingDocument(data: preserved).annotations(1)
        XCTAssertNil(items.first?.noteIcon)
    }
}
