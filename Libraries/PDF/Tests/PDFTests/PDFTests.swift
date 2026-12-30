import PDFCore
import CoreGraphics
@testable import PDF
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
        let output = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: output))
        var bounds = CGRect(x: 0, y: 0, width: 64, height: 64)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        let document = try PDFDocumentRef(data: output as Data)
        XCTAssertEqual(document.numberOfPages, 1)
        let page = try XCTUnwrap(document.page(at: 1))
        XCTAssertTrue(try PDFPageLabels.read(pageCount: 1) { _ in page }.isEmpty)
    }

    @MainActor func testNativeWorkerRotatedTiles() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var paper = CGRect(x: 0, y: 0, width: 64, height: 64)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &paper, nil))
        context.beginPDFPage(nil)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 8, y: 8, width: 16, height: 16))
        context.endPDFPage()
        context.closePDF()
        let worker = PDFRenderWorker()
        let session = UUID()
        for (angle, x, y) in [(0, 0, 32), (90, 0, 0), (180, 32, 0), (270, 32, 32)] {
            let tile = CGRect(x: x, y: y, width: 32, height: 32)
            let spec = PDFRaster(session: session, index: 0, box: PDFDisplayBox.mediaBox.rawValue,
                                 bounds: paper, rotation: angle, size: paper.size, region: tile, sample: tile,
                                 tileSize: 32, bleed: 0)
            let result = await worker.draw(spec, url: url)
            let image = try XCTUnwrap(result?.image)
            let bytes = try XCTUnwrap(image.dataProvider?.data)
            let pixels = try XCTUnwrap(CFDataGetBytePtr(bytes))
            XCTAssertEqual(pixels[0], 255)
            XCTAssertEqual(pixels[16 * image.bytesPerRow + 16 * 4], 0)
        }
        await worker.close(session)
    }

    func testFieldFormula() throws {
        let evaluator = try XCTUnwrap(PDFFormula.evaluator())
        let expression = try XCTUnwrap(PDFFormula("event.value = this.getField('A').value * 2;", evaluator: evaluator))
        XCTAssertEqual(expression.dependencies, ["A"])
        XCTAssertEqual(expression.value(fields: ["A": "3"], current: "", evaluator: evaluator), "6")
        XCTAssertNil(PDFFormula("app.alert('unexpected')", evaluator: evaluator))
    }
}
