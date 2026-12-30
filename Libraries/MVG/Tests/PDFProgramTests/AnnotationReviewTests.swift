import CoreGraphics
import Foundation
import PDFCatalogCore
@testable @_spi(PDFRendering) import PDFCore
@testable import PDFRenderer
import XCTest

final class AnnotationReviewTests: XCTestCase {
    @MainActor private func pixels(_ data: Data, _ mode: AnnotationMode) async throws -> Data {
        let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 320,
            size: CGSize(width: 80, height: 60), annotations: mode)
        return try XCTUnwrap(image.dataProvider?.data) as Data
    }

    @MainActor func testReviewHistorySurvivesEditingWithoutVisibleNotes() async throws {
        let initial = fixture("", annotation: """
            /Annots [<< /Subtype /Highlight /Rect [18 20 60 48] /QuadPoints [20 46 58 46 20 22 58 22]
            /F 4 /Contents (Original) /NM (mark) /T (Writer) /C [1 1 0] >>]
            """)
        let editor = try PDFEditingDocument(data: initial)
        let baseline = try await pixels(initial, .screen)
        var history = [PDFReviewState]()
        for state: PDFReviewState in [.accepted, .rejected, .cancelled, .completed, .reset] {
            history.append(state)
            try await editor.apply([.init(page: 1, action: .review(index: 0, state: state, author: "审阅者"))],
                                   expected: editor.revision)
            let saved = await editor.data
            let annotations = try await PDFReadingDocument(data: saved).annotations(1)
            XCTAssertEqual(annotations.count, 1)
            let item = try XCTUnwrap(annotations.first)
            XCTAssertEqual(item.reviewHistory.map(\.state), history)
            XCTAssertEqual(item.review?.author, "审阅者")
            XCTAssertNotNil(item.review?.date)
            XCTAssertEqual(item.author, "Writer")
            XCTAssertEqual(item.identifier, "mark")
            XCTAssertEqual(item.contents, "Original")
            let pdf = try XCTUnwrap(CGPDFDocument(try XCTUnwrap(CGDataProvider(data: saved as CFData))))
            let reviews = PDFCatalogAnnotation.reviewReplies(in: try XCTUnwrap(pdf.page(at: 1)?.dictionary))
            XCTAssertEqual(reviews.states[0]?.state, state)
            XCTAssertEqual(reviews.states[0]?.completed, state == .completed)
            XCTAssertEqual(reviews.parents.count, history.count)
            let screen = try await pixels(saved, .screen)
            let printed = try await pixels(saved, .print)
            XCTAssertEqual(baseline, screen)
            XCTAssertEqual(baseline, printed)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("review-\(state.rawValue).pdf"))
            }
        }
        let before = await editor.data
        let edits = [
            PDFEdit(page: 1, action: .comment(index: 0, text: "Updated")),
            PDFEdit(page: 1, action: .review(index: 0, state: .completed, author: "Second")),
            PDFEdit(page: 1, action: .reply(index: 0, text: "Ordinary", author: "Writer"))
        ]
        try await editor.apply(edits, expected: editor.revision)
        let edited = await editor.data
        let result = try await PDFReadingDocument(data: edited).annotations(1)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first?.contents, "Updated")
        XCTAssertEqual(result.first?.reviewHistory.count, 6)
        XCTAssertEqual(result.first?.review?.author, "Second")
        XCTAssertEqual(result.last?.replyTo, 0)
        await editor.undo()
        let undone = await editor.data
        XCTAssertEqual(undone, before)
        await editor.redo()
        let redone = await editor.data
        XCTAssertEqual(redone, edited)
        try await editor.apply([.init(page: 1, action: .remove(index: 0))], expected: editor.revision)
        let deleted = await editor.data
        let remaining = try await PDFReadingDocument(data: deleted).annotations(1)
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.contents, "Ordinary")
        XCTAssertNil(remaining.first?.replyTo)
        XCTAssertNil(remaining.first?.review)
        let pdf = try XCTUnwrap(CGPDFDocument(try XCTUnwrap(CGDataProvider(data: deleted as CFData))))
        XCTAssertTrue(PDFCatalogAnnotation.reviewReplies(in: try XCTUnwrap(pdf.page(at: 1)?.dictionary)).parents.isEmpty)
    }

    @MainActor func testRemovingReviewThreadWithItsRootKeepsOtherNotes() throws {
        func source(flags: Int) -> Data {
            fixture("", annotation: "/Annots [10 0 R 11 0 R 12 0 R 13 0 R]", extraObjects: [
                "<< /Subtype /Square /Rect [20 20 40 40] /Contents (Root) >>",
                "<< /Subtype /Text /Rect [0 0 1 1] /F 26 /IRT 10 0 R /StateModel (Review) /State (Completed) >>",
                "<< /Subtype /Text /Rect [0 0 1 1] /F \(flags) /IRT 11 0 R /StateModel (Review) /State (None) >>",
                "<< /Subtype /Text /Rect [45 20 60 35] /Contents (Other) >>"
            ])
        }
        for flags in [26, 128] {
            let doc = try XCTUnwrap(PDFDocument(data: source(flags: flags)))
            let page = try XCTUnwrap(doc.page(at: 0))
            let marks = page.annotations
            XCTAssertEqual(marks.count, 4)
            page.removeAnnotation(marks[2])
            XCTAssertThrowsError(try doc.serialized())
            page.removeAnnotation(marks[0])
            page.removeAnnotation(marks[1])
            if flags == 128 {
                XCTAssertThrowsError(try doc.serialized())
            } else {
                let reopened = try XCTUnwrap(PDFDocument(data: doc.serialized()))
                let saved = try XCTUnwrap(reopened.page(at: 0))
                XCTAssertEqual(saved.annotations.map(\.contents), ["Other"])
            }
        }
    }

    @MainActor func testImportedReviewChainsAndProtectedTargets() async throws {
        let data = fixture("", annotation: "/Annots [10 0 R 11 0 R 12 0 R 13 0 R 14 0 R]", extraObjects: [
            "<< /Subtype /Text /Rect [20 20 40 40] /Contents (Root) >>",
            "<< /Subtype /Text /Rect [0 0 1 1] /F 26 /IRT 10 0 R /StateModel (Review) /State (Accepted) /M (D:20230101) >>",
            "<< /Subtype /Text /Rect [0 0 1 1] /F 26 /IRT 11 0 R /StateModel (Review) /State (Completed) /M (D:20230101) >>",
            "<< /Subtype /Text /Rect [0 0 1 1] /F 26 /IRT 10 0 R /StateModel (Review) /State (Rejected) /M (D:20220101) >>",
            "<< /Subtype /Text /Rect [44 20 56 30] /F 128 >>"
        ])
        let items = try await PDFReadingDocument(data: data).annotations(1)
        XCTAssertEqual(items.first?.reviewHistory.map(\.state), [.rejected, .accepted, .completed])
        let editor = try PDFEditingDocument(data: data)
        for index in [1, 4, 8] {
            do {
                try await editor.apply([.init(page: 1, action: .review(index: index, state: .accepted, author: nil))],
                                       expected: editor.revision)
                XCTFail("Protected review target accepted")
            } catch {}
            let unchanged = await editor.data
            XCTAssertEqual(unchanged, data)
        }
        try await editor.apply([.init(page: 1, action: .review(index: 0, state: .reset, author: nil))],
                               expected: editor.revision)
        let edited = await editor.data
        let final = try await PDFReadingDocument(data: edited).annotations(1)
        XCTAssertEqual(final.first?.reviewHistory.map(\.state), [.rejected, .accepted, .completed, .reset])
    }
}
