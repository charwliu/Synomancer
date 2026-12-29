import CoreGraphics
import Foundation
@testable @_spi(PDFRendering) import PDFCore
@testable import PDFRenderer
import XCTest

final class MarkupTests: XCTestCase {
    @MainActor func testChangeMarkupKeepingDiscussion() async throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
        let page = try XCTUnwrap(doc.page(at: 0))
        let mark = PDFAnnotation(bounds: CGRect(x: 18, y: 22, width: 48, height: 20),
                                 forType: .highlight, withProperties: nil)
        mark.contents = "Original"
        mark.userName = "Reviewer"
        page.addAnnotation(mark)
        let editor = try PDFEditingDocument(data: doc.serialized())
        let reply = PDFEdit(page: 1, action: .reply(index: 0, text: "Reply", author: "Other"))
        try await editor.apply([reply], expected: editor.revision)
        var saved = await editor.data
        let items = try await PDFReadingDocument(data: saved).annotations(1)
        let identifier = try XCTUnwrap(items.first?.identifier)
        var images = Set<Data>()
        for style: PDFMarkupStyle in [.underline, .strikeOut, .squiggly, .highlight, .redact] {
            let reopened = try XCTUnwrap(PDFDocument(data: saved))
            let current = try XCTUnwrap(reopened.page(at: 0)?.annotations.first)
            let points = try XCTUnwrap(current.quadrilateralPoints)
            switch style {
            case .underline: current.markupType = .underline
            case .strikeOut: current.markupType = .strikeOut
            case .highlight: current.markupType = .highlight
            case .redact: current.markupType = .redact
            case .squiggly: current.markupStyle = .squiggly
            }
            current.contents = style.rawValue
            saved = try reopened.serialized()
            let updated = try XCTUnwrap(PDFDocument(data: saved)?.page(at: 0)?.annotations.first)
            XCTAssertEqual(updated.quadrilateralPoints, points)
            XCTAssertEqual(updated.markupStyle, style)
            XCTAssertEqual(updated.markupType, current.markupType)
            let annotations = try await PDFReadingDocument(data: saved).annotations(1)
            XCTAssertEqual(annotations.first?.identifier, identifier)
            XCTAssertEqual(annotations.first?.author, "Reviewer")
            XCTAssertEqual(annotations.first?.contents, style.rawValue)
            XCTAssertEqual(annotations.first { $0.contents == "Reply" }?.replyTo, 0)
            let image = try await PDFMetalDocument(data: saved).pageImage(page: 1, width: 320)
            XCTAssertTrue(images.insert(try XCTUnwrap(image.dataProvider?.data) as Data).inserted)
            if let dir = ProcessInfo.processInfo.environment["PDF_PRINT_OUTPUT"] {
                try saved.write(to: URL(fileURLWithPath: dir).appendingPathComponent("markup-\(style.rawValue).pdf"))
            }
        }
    }

    @MainActor func testViewerMarkupOnDirectPerimeterQuads() async throws {
        let source = fixture("", rotation: 90, annotation: """
            /Annots [<< /Subtype /Underline /Rect [20 20 60 50] /C [1 .5 0] /CA 1
            /QuadPoints [20 20 60 20 60 30 20 30 20 40 60 40 60 50 20 50] >>]
            """)
        let editor = try PDFEditingDocument(data: source)
        var edit = PDFEdit(page: 1, action: .comment(index: 0, text: "Edited"))
        edit.markupStyle = .highlight
        try await editor.apply([edit], expected: editor.revision)
        let data = await editor.data
        let doc = try XCTUnwrap(PDFDocument(data: data))
        let mark = try XCTUnwrap(doc.page(at: 0)?.annotations.first)
        XCTAssertEqual(mark.markupType, .highlight)
        XCTAssertEqual(mark.type, "Highlight")
        XCTAssertEqual(mark.contents, "Edited")
        XCTAssertEqual(mark.quadrilateralPoints, PDFDocument(data: source)?.page(at: 0)?.annotations.first?.quadrilateralPoints)
        let pdf = try XCTUnwrap(CGPDFDocument(try XCTUnwrap(CGDataProvider(data: data as CFData))))
        let annotations = try XCTUnwrap(list(try XCTUnwrap(pdf.page(at: 1)?.dictionary), "Annots"))
        var item: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFArrayGetDictionary(annotations, 0, &item))
        var opacity: CGFloat = 0
        XCTAssertTrue(CGPDFDictionaryGetNumber(try XCTUnwrap(item), "CA", &opacity))
        XCTAssertEqual(opacity, 0.32, accuracy: 0.00001)
        // Changing the annotation creates a pending redaction. Permanent
        // content removal is a separate edit.
        let points = try XCTUnwrap(mark.quadrilateralPoints)
        mark.markupType = .redact
        let saved = try doc.serialized()
        let reopened = try XCTUnwrap(PDFDocument(data: saved)?.page(at: 0)?.annotations.first)
        XCTAssertEqual(reopened.type, "Redact")
        XCTAssertEqual(reopened.markupType, .redact)
        XCTAssertEqual(reopened.quadrilateralPoints, points)
        XCTAssertEqual(reopened.contents, "Edited")
    }

    @MainActor func testMarkupWithColorAndGeometry() throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture("")))
        let mark = PDFAnnotation(bounds: CGRect(x: 18, y: 22, width: 40, height: 16),
                                 forType: .highlight, withProperties: nil)
        doc.page(at: 0)?.addAnnotation(mark)
        let edited = try XCTUnwrap(PDFDocument(data: doc.serialized()))
        let current = try XCTUnwrap(edited.page(at: 0)?.annotations.first)
        current.markupType = .strikeOut
        current.bounds.origin.x += 4
        current.color = PDFAnnotationColor(red: 1, green: 0, blue: 0, alpha: 1)
        let result = try XCTUnwrap(PDFDocument(data: edited.serialized())?.page(at: 0)?.annotations.first)
        XCTAssertEqual(result.type, "StrikeOut")
        XCTAssertEqual(result.bounds, current.bounds)
    }
}
