import PDFKit
import SwiftPDF
import XCTest

final class ReaderPDFTests: XCTestCase {
    func testSpreadNavigationAndProgress() {
        let stops = ReaderPDFPageStops(pageCount: 6, spread: true, cover: true)
        XCTAssertEqual(stops.pages(containing: 0), 0...0)
        XCTAssertEqual(stops.nextPage(from: 5, forward: false), 3)
        XCTAssertEqual(stops.nextPage(from: 3, forward: true), 5)
        XCTAssertEqual(stops.pages(at: 1), 5...5)
        for page in 0..<6 {
            XCTAssertEqual(stops.pages(at: stops.fraction(for: page)), stops.pages(containing: page))
        }
    }

    func testUnauthoredPageLabels() throws {
        let document = PDFDocument()
        document.insert(PDFPage(), at: 0)
        XCTAssertTrue(try ReaderPDFPageLabels.read(in: document).isEmpty)
    }

    func testFieldFormula() throws {
        let evaluator = try XCTUnwrap(ReaderPDFFormula.evaluator())
        let expression = try XCTUnwrap(ReaderPDFFormula("event.value = this.getField('A').value * 2;", evaluator: evaluator))
        XCTAssertEqual(expression.dependencies, ["A"])
        XCTAssertEqual(expression.value(fields: ["A": "3"], current: "", evaluator: evaluator), "6")
        XCTAssertNil(ReaderPDFFormula("app.alert('unexpected')", evaluator: evaluator))
    }
}
