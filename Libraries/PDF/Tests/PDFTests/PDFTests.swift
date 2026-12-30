@_spi(PDFRendering) import PDFCore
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

extension PDFTests {
    func testNativeOutputStreamsIdenticalPagesAndRefusesPartialPublication() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let rect = CGRect(x: -8, y: 5, width: 300, height: 400)
        let memory = try PDFOutput()
        let file = try PDFOutput(url: url)
        for output in [memory, file] {
            for i in 0..<2 {
                try output.drawPage(in: rect) { page in
                    page.setLineWidth(0)
                    page.move(to: CGPoint(x: i, y: 20))
                    page.addLine(to: CGPoint(x: 50, y: 20))
                    page.strokePath()
                }
            }
        }
        let data = try memory.finish()
        XCTAssertTrue(try file.finish().isEmpty)
        XCTAssertThrowsError(try PDFOutput(url: url))
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(try PDFDocumentRef(data: data).numberOfPages, 2)
        XCTAssertNil(data.range(of: Data("/Prev".utf8)))
        XCTAssertNotNil(data.range(of: Data("0 w".utf8)))
        XCTAssertThrowsError(try memory.finish())
        let broken = try PDFOutput()
        try broken.drawPage(in: rect) { _ in }
        XCTAssertThrowsError(try broken.drawPage(in: rect) { $0.saveGState() })
        XCTAssertThrowsError(try broken.finish())
    }

    func testNativeGlyphSubsetsKeepUnicodeAcrossCodeBoundary() throws {
        let output = try PDFOutput()
        let values = (0..<260).map { String(UnicodeScalar(0x4e00 + $0)!) } + ["fi", "𠀀"]
        try output.drawPage(in: CGRect(x: 0, y: 0, width: 3000, height: 60)) { page in
            for (i, value) in values.enumerated() {
                // Identical outlines still need distinct character mappings.
                try page.glyph(1, text: value, font: "Fixture", size: 10,
                               matrix: CGAffineTransform(translationX: Double(i * 10 + 5), y: 20), advance: 1000) {
                    CGPath(rect: CGRect(x: 0, y: -100, width: 900, height: 900), transform: nil)
                }
            }
        }
        let data = try output.finish()
        XCTAssertEqual(try PDFReadingSnapshot(data: data).text(1).text, values.joined())
    }

    func testShapedTextSharesInkAndSearchableClusters() throws {
        let text = "office x\u{0301} 校订版"
        let line = try XCTUnwrap(PDFShapedText(text, size: 20, width: 400, alignment: .center).lines.first)
        XCTAssertEqual(line.origin.x, (400 - line.advance) / 2, accuracy: 0.01)
        XCTAssertFalse(try line.path().isEmpty)
        let output = try PDFOutput()
        try output.drawPage(in: CGRect(x: 0, y: 0, width: 400, height: 100)) { page in
            try line.write(to: page, at: CGAffineTransform(translationX: line.origin.x, y: 50))
        }
        let reopened = try PDFReadingSnapshot(data: output.finish())
        XCTAssertEqual(try reopened.text(1).text.filter { !$0.isWhitespace }, text.filter { !$0.isWhitespace })
    }
}
