import XCTest
@_spi(Reader) import EBook
@testable import EBookLayout
@_spi(Reader) import EBookSystemRenderer
import PDFKit

final class HBScreenBaselineTests: XCTestCase {
    private func mixedPage(vertical: Bool = false) throws -> EBookLayout {
        let book = FileLayoutBook(source: .directory(Bundle.module.bundleURL), paths: ["mixed.xhtml"])
        let prose = String(repeating: "Mixed 中文 <span style='font-size:13px'>small</span> body. ", count: 90)
        let html = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body style="writing-mode:\(vertical ? "vertical-rl" : "horizontal-tb")">
        <h1 style="font-size:31px">Title</h1><p style="font-size:18px;line-height:1.35">\(prose)</p>
        </body></html>
        """
        var builder = EBookChapterBuilder(support: TestStyles.self, reference: .init(path: book.paths[0]))
        try builder.read(Markup.read(Data(html.utf8)), publicationLanguage: "en", fixedMarkup: false)
        let chapter = builder.finish(spineIndex: 0, packageSteps: book.spine[0].cfiSteps, imagePage: nil, fixedMarkup: false)
        return try EBookLayout(package: book, chapter: chapter, configuration: .init(
            viewport: CGSize(width: 480, height: 640), appearance: .init(columns: .single, textBackend: .harfBuzz)))
    }

    func testMixedSizesAlignEachScreenRunWithoutChangingLayoutOrPDF() throws {
        let layout = try mixedPage()
        let lines = layout.pages[0].columns.flatMap(\.lines)
        let original = lines.map(\.baseline)
        let ranges = layout.pages.map(\.layoutRange)
        XCTAssertGreaterThan(ranges.count, 1)
        XCTAssertGreaterThan(lines.count, 5)
        XCTAssertTrue(lines.allSatisfy { $0.textBackend == .harfBuzz })
        XCTAssertTrue(original.contains { ($0.y * 2).rounded() != $0.y * 2 })
        let page = EBookNativePage(layout: layout, index: 0)
        let crop = CGRect(x: 0.25, y: 0.375, width: 470, height: 630)
        for scale: CGFloat in [1, 2, 3] {
            let snapshot = try XCTUnwrap(EBookTextPageSnapshot(page, crop: crop, pixelsPerPoint: scale))
            let atlas = try XCTUnwrap(snapshot.surface.artwork.hbAtlas)
            var baselines = Set<Double>()
            for command in atlas.commands {
                guard case .text(let blob, _) = command else { continue }
                for run in blob.runs {
                    let y = (run.runToUser.ty - snapshot.crop.minY) * scale
                    XCTAssertEqual(y, y.rounded(), accuracy: 1e-8)
                    baselines.insert(y.rounded())
                }
            }
            XCTAssertEqual(baselines, Set(original.map { (($0.y - snapshot.crop.minY) * scale).rounded() }))
        }
        let pdf = try SystemPageRenderer().pdfData(for: layout)
        let document = try XCTUnwrap(PDFDocument(data: pdf))
        XCTAssertEqual(document.pageCount, ranges.count)
        XCTAssertTrue(document.string?.contains("Title") == true)
        XCTAssertEqual(layout.pages.map(\.layoutRange), ranges)
        XCTAssertEqual(layout.pages[0].columns.flatMap(\.lines).map(\.baseline), original)
    }

    func testHalfPixelTieMatchesFlippedBitmap() throws {
        let layout = try mixedPage()
        let row = try XCTUnwrap(layout.pages[0].columns.first?.lines.first)
        let line = row.translated(x: 0, y: 64.25 - row.baseline.y)
        let topDown = CGAffineTransform(scaleX: 2, y: 2)
        let flipped = CGAffineTransform(a: 2, b: 0, c: 0, d: -2, tx: 0, ty: 1280)
        XCTAssertEqual(line.alignedForScreen(topDown).baseline.y, 64.5, accuracy: 1e-8)
        XCTAssertEqual(line.alignedForScreen(flipped).baseline.y, 64.5, accuracy: 1e-8)
    }

    func testDeviceTranslationAndFlippedAxesPreserveAdvances() throws {
        for vertical in [false, true] {
            let layout = try mixedPage(vertical: vertical)
            let pixels = CGAffineTransform(a: 2, b: 0, c: 0, d: -2, tx: 0.25, ty: 1200.375)
            for line in layout.pages[0].columns.flatMap(\.lines) {
                XCTAssertEqual(line.mode == .horizontal, !vertical)
                let aligned = line.alignedForScreen(pixels)
                let device = aligned.baseline.applying(pixels)
                let cross = vertical ? device.x : device.y
                XCTAssertEqual(cross, cross.rounded(), accuracy: 1e-8)
                XCTAssertEqual(vertical ? aligned.baseline.y : aligned.baseline.x,
                               vertical ? line.baseline.y : line.baseline.x)
                XCTAssertEqual(line.alignedForScreen(nil).baseline, line.baseline)
                XCTAssertEqual(line.alignedForScreen(pixels.rotated(by: 0.3)).baseline, line.baseline)
            }
        }
    }
}
