import PDFKit
import PDF
import XCTest

final class PDFTests: XCTestCase {
    func testSpreadNavigationAndProgress() {
        let stops = PDFPageStops(pageCount: 6, spread: true, cover: true)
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
        XCTAssertTrue(try PDFPageLabels.read(pageCount: document.pageCount) { document.page(at: $0)?.pageRef }.isEmpty)
    }

    func testFieldFormula() throws {
        let evaluator = try XCTUnwrap(PDFFormula.evaluator())
        let expression = try XCTUnwrap(PDFFormula("event.value = this.getField('A').value * 2;", evaluator: evaluator))
        XCTAssertEqual(expression.dependencies, ["A"])
        XCTAssertEqual(expression.value(fields: ["A": "3"], current: "", evaluator: evaluator), "6")
        XCTAssertNil(PDFFormula("app.alert('unexpected')", evaluator: evaluator))
    }
}
