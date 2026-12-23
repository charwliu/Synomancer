@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookSystemRenderer
import EBookLayout
import EBookStyles
import XCTest
@_spi(Reader) import EBook

private enum TestStyles: LayoutStyleSupport {
    static let formulaLabel = "Formula"
}

/// No Reader models or format-specific publication objects participate in layout.
private struct LayoutBook: ChapterFlowPublication {
    let chapterOpenings = EBookChapterOpenings()
    let decodedImages = EBookDecodedImages()
    let language: String? = "en"
    let readingDirection: String? = nil
    let spine: [ChapterModel.SpineItem]
    let chapters: [ParsedChapter]
    var chapterStyles: any ChapterStyleSupport.Type { TestStyles.self }

    init(_ bodies: [String], fixed: CGSize? = nil) throws {
        let items = bodies.indices.map {
            ChapterModel.SpineItem.kindle(index: $0, id: "part-\($0)", mediaType: "application/xhtml+xml", isLinear: true)
        }
        spine = items
        chapters = try bodies.enumerated().map { index, body in
            let markup = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>\(body)</body></html>"
            var builder = EBookChapterBuilder(support: TestStyles.self, reference: .init(path: String(index)))
            try builder.read(Markup.read(Data(markup.utf8)), publicationLanguage: "en",
                             fixedMarkup: fixed != nil, fixedPageSize: fixed)
            return builder.finish(spineIndex: index, packageSteps: items[index].cfiSteps, imagePage: nil,
                                  fixedMarkup: fixed != nil, fixedPageSize: fixed)
        }
    }

    func chapter(at index: Int) throws -> ParsedChapter { chapters[index] }
    func isSVGImage(_ reference: EBookReference) -> Bool { false }
    func data(for reference: EBookReference, limit: Int) throws -> Data? { nil }
    func fontData(for reference: EBookReference, limit: Int) throws -> Data? { nil }
    func styleResource(_ href: String, from source: String) -> EBookReference? { nil }
    func stylesheet(for reference: EBookReference, limit: Int) throws -> String? { nil }
}

final class LayoutTests: XCTestCase {
    func testSharedStyleShorthands() throws {
        let font = TestStyles.expand("font", value: "italic bold 20px/1.4 'A B', serif", pending: false)
        XCTAssertEqual(font["font-size"], "20px")
        XCTAssertEqual(font["font-weight"], "bold")
        XCTAssertEqual(font["line-height"], "1.4")
        XCTAssertEqual(EBookCSS.families(try XCTUnwrap(font["font-family"])), ["A B", "serif"])
        let decoration = TestStyles.expand("text-decoration", value: "red underline wavy", pending: false)
        XCTAssertEqual(decoration["text-decoration-line"], "underline")
        XCTAssertEqual(decoration["text-decoration-style"], "wavy")
        XCTAssertEqual(TestStyles.expand("font", value: "var(--body)", pending: true)["font-size"], "var(--body)")
        let background = TestStyles.expand("background", value: "linear-gradient(red, blue) center / cover no-repeat", pending: false)
        let logical = TestStyles.expand("background", value: "url(a.png) inline-start top", pending: false)
        XCTAssertEqual(logical["background-position"], "inline-start top")
        XCTAssertEqual(background["background-size"], "cover")
        XCTAssertEqual(background["background-blend-mode"], "normal")
        XCTAssertEqual(TestStyles.expand("border", value: "1px solid red", pending: false)["border-right-style"], "solid")
    }


    func testSourceCoverageAndHitTesting() throws {
        let book = try LayoutBook(["<p>" + String(repeating: "Chapter 漢字 😀 example. ", count: 220) + "</p>"])
        let chapter = try book.chapter(at: 0)
        for columns in [LayoutAppearance.Columns.single, .double] {
            let config = EBookLayout.Configuration(viewport: CGSize(width: 800, height: 420),
                                                    appearance: .init(columns: columns))
            let layout = try EBookLayout(package: book, chapter: chapter, configuration: config)
            XCTAssertGreaterThan(layout.pages.count, 1)
            var next = 0
            for page in layout.pages.indices {
                let range = try XCTUnwrap(layout.logicalRange(onPage: page))
                XCTAssertEqual(range.lowerBound, next)
                XCTAssertFalse(range.isEmpty)
                XCTAssertNotNil(Range(NSRange(range), in: chapter.text.string))
                XCTAssertEqual(layout.pageIndex(forLogicalOffset: range.lowerBound), page)
                next = range.upperBound
            }
            XCTAssertEqual(next, chapter.text.length)
            let rect = try XCTUnwrap(layout.selectionRects(for: 0..<1, onPage: 0).first)
            let hit = try XCTUnwrap(layout.hit(at: CGPoint(x: rect.midX, y: rect.midY), onPage: 0))
            XCTAssertTrue((0...1).contains(hit.logicalOffset))
        }
    }

    func testDoubleColumnContinuationRespectsReopeningBoundary() throws {
        let book = try LayoutBook(["<p>First chapter.</p>", "<p>Second chapter.</p>"])
        var config = EBookLayout.Configuration(viewport: CGSize(width: 960, height: 640),
                                               appearance: .init(columns: .double))
        func section(_ index: Int) throws -> EBookLayout {
            try .paginatedSection(package: book, chapter: book.chapter(at: index),
                                   configuration: config, imageDimensions: [:])
        }
        let first = try section(0)
        XCTAssertEqual(first.followingContinuation?.layout.chapter.spineIndex, 1)
        XCTAssertNotNil(try section(1).openingLeaf)
        config.leftPageSection = 1
        XCTAssertNil(try section(1).openingLeaf)
        XCTAssertNil(try section(0).followingContinuation)
    }

    func testTableFragmentsPreserveCellHits() throws {
        let rows = (0..<48).map { "<tr><td>Row \($0)</td><td>Value</td></tr>" }.joined()
        let book = try LayoutBook(["<table><tbody>\(rows)</tbody></table>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                                     configuration: .init(viewport: CGSize(width: 480, height: 360),
                                                          appearance: .init(columns: .single)))
        let fragments = layout.pages.compactMap { $0.table?.fragment }
        XCTAssertGreaterThan(fragments.count, 1)
        var offsets = Set<Int>()
        for fragment in fragments {
            for cell in fragment.cells where !cell.repeatHeading {
                let line = try XCTUnwrap(cell.lines.first)
                let point = CGPoint(x: line.bounds.midX, y: line.bounds.midY)
                let hit = try XCTUnwrap(layout.tableHit(at: point, in: fragment))
                XCTAssertTrue(cell.source.range.contains(hit.logicalOffset))
                XCTAssertTrue(offsets.insert(cell.source.range.lowerBound).inserted)
            }
        }
        XCTAssertEqual(offsets.count, 96)
    }

    func testFixedPageCoordinatesAndPanLimits() throws {
        let size = CGSize(width: 480, height: 640)
        let book = try LayoutBook(["<p style=\"position:absolute;left:80px;top:100px\">Fixed</p>"], fixed: size)
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                                     configuration: .init(viewport: size, appearance: .init()))
        XCTAssertEqual(layout.pages.count, 1)
        let point = try XCTUnwrap(layout.fixedTextPoint(for: 0, onPage: 0))
        XCTAssertTrue((0...1).contains(point.x) && (0...1).contains(point.y))
        let corner = LayoutPagePoint(x: 1, y: 1)
        XCTAssertEqual(corner.panOffset(in: CGRect(origin: .zero, size: size), canvas: size,
                                        viewport: CGSize(width: 300, height: 400), at: .zero),
                       CGPoint(x: 180, y: 240))
    }
}

extension LayoutTests {
    func testDisplayUnitPreflightAndPlacement() throws {
        let book = try LayoutBook(["<p>Native page</p>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                                     configuration: .init(viewport: CGSize(width: 400, height: 600),
                                                          appearance: .init(columns: .single)))
        let context = try XCTUnwrap(CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let renderer = EBookDisplayRenderer(system: SystemPageRenderer())
        let page = EBookNativePage(layout: layout, index: 0)
        let left = EBookRenderSheet(page: page, clip: CGRect(x: 0, y: 0, width: 20, height: 40))
        let right = EBookRenderSheet(page: page, origin: CGPoint(x: 40, y: 0))
        let invalid = EBookRenderSheet(page: EBookNativePage(layout: layout, index: layout.pages.count))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertFalse(renderer.draw([left, invalid], in: context))
        XCTAssertEqual(pixels[0], 0)
        XCTAssertTrue(renderer.draw([left, right], in: context))
        XCTAssertGreaterThan(pixels[0], 0)
        XCTAssertEqual(pixels[30], 0)
        XCTAssertGreaterThan(pixels[40], 0)
        XCTAssertEqual(context.ctm, .identity)
    }
}
