@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookSystemRenderer
@testable import EBookLayout
import SVG
import SVGSystemRenderer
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

    let images: [String: Data]

    init(_ bodies: [String], fixed: CGSize? = nil, standalone: Bool = false, images: [String: Data] = [:]) throws {
        self.images = images
        let items = bodies.indices.map {
            ChapterModel.SpineItem.kindle(index: $0, id: "part-\($0)", mediaType: "application/xhtml+xml", isLinear: true)
        }
        spine = items
        chapters = try bodies.enumerated().map { index, body in
            let markup = standalone ? body : "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>\(body)</body></html>"
            var builder = EBookChapterBuilder(support: TestStyles.self, reference: .init(path: String(index)))
            try builder.read(Markup.read(Data(markup.utf8)), publicationLanguage: "en",
                             fixedMarkup: fixed != nil, fixedPageSize: fixed)
            return builder.finish(spineIndex: index, packageSteps: items[index].cfiSteps, imagePage: nil,
                                  fixedMarkup: fixed != nil, fixedPageSize: fixed)
        }
    }

    func chapter(at index: Int) throws -> ParsedChapter { chapters[index] }
    func isSVGImage(_ reference: EBookReference) -> Bool { images[reference.path] != nil }
    func data(for reference: EBookReference, limit: Int) throws -> Data? {
        guard let data = images[reference.path], data.count <= limit else { return nil }
        return data
    }
    func fontData(for reference: EBookReference, limit: Int) throws -> Data? { nil }
    func styleResource(_ href: String, from source: String) -> EBookReference? { nil }
    func stylesheet(for reference: EBookReference, limit: Int) throws -> String? { nil }
}

private struct FileLayoutBook: ChapterFlowPublication {
    enum Source {
        case archive(Archive)
        case directory(URL)
    }
    let source: Source
    let paths: [String]
    let chapterOpenings = EBookChapterOpenings()
    let decodedImages = EBookDecodedImages()
    let language: String? = "en"
    let readingDirection: String? = nil
    var chapterStyles: any ChapterStyleSupport.Type { TestStyles.self }
    var spine: [ChapterModel.SpineItem] {
        paths.enumerated().map { .kindle(index: $0.offset, id: $0.element,
                                        mediaType: "application/xhtml+xml", isLinear: true) }
    }

    func chapter(at index: Int) throws -> ParsedChapter {
        let path = paths[index]
        let bytes = try XCTUnwrap(data(for: .init(path: path), limit: LayoutResourceLimit.bytes))
        var builder = EBookChapterBuilder(support: TestStyles.self, reference: .init(path: path))
        try builder.read(Markup.read(bytes), publicationLanguage: language, stylesheetPublication: self)
        return builder.finish(spineIndex: index, packageSteps: spine[index].cfiSteps, imagePage: nil)
    }

    func isSVGImage(_ reference: EBookReference) -> Bool { reference.path.hasSuffix(".svg") }
    func data(for reference: EBookReference, limit: Int) throws -> Data? {
        switch source {
        case .archive(let archive): return try archive.data(for: reference.path, limit: limit)
        case .directory(let directory):
            let bytes = try Data(contentsOf: directory.appendingPathComponent(reference.path))
            guard bytes.count <= limit else { throw ArchiveError.resourceLimit }
            return bytes
        }
    }
    func fontData(for reference: EBookReference, limit: Int) throws -> Data? { try data(for: reference, limit: limit) }
    func styleResource(_ href: String, from source: String) -> EBookReference? { .init(href: href, from: source) }
    func stylesheet(for reference: EBookReference, limit: Int) throws -> String? {
        try data(for: reference, limit: limit).flatMap { String(data: $0, encoding: .utf8) }
    }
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


    func testAdjacentForcedPageBreaksAndChapterBoundaries() throws {
        let book = try LayoutBook([
            """
            <p style="break-before:page">First.</p>
            <div style="page-break-after:always"></div>
            <div style="page-break-before:always"></div>
            <p style="break-after:page">Second.</p>
            """,
            "<p>Third.</p>",
            "<h1 style='page-break-before:always'>New section.</h1>"
        ])
        var config = EBookLayout.Configuration(viewport: CGSize(width: 960, height: 640),
                                               appearance: .init(columns: .double))
        func layout(_ index: Int) throws -> EBookLayout {
            try .paginatedSection(package: book, chapter: book.chapter(at: index), configuration: config, imageDimensions: [:])
        }
        let paged = try layout(0)
        XCTAssertEqual(paged.pages.count, 2)
        XCTAssertTrue(paged.visibleText(onPage: 0).contains("First."))
        XCTAssertFalse(paged.visibleText(onPage: 0).contains("Second."))
        XCTAssertTrue(paged.visibleText(onPage: 1).contains("Second."))
        XCTAssertNil(paged.followingContinuation)
        XCTAssertNil(try layout(1).followingContinuation)
        XCTAssertNil(try layout(2).openingLeaf)
        config.appearance.flow = .scrolled
        XCTAssertEqual(try layout(0).pages.count, 1)
    }

    func testHangingIndentKeepsFirstLineInsideColumn() throws {
        let book = try LayoutBook([
            "<p style='margin:0 0 0 1.2em;text-indent:-1.2em'><a href='#chapter'>Chapter 1: "
            + String(repeating: "directory entry ", count: 16) + "</a></p>"
        ])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: CGSize(width: 390, height: 640), appearance: .init()), imageDimensions: [:])
        let column = try XCTUnwrap(layout.pages.first?.columns.first)
        XCTAssertGreaterThan(column.lines.count, 1)
        XCTAssertEqual(column.lines[0].baseline.x, column.bounds.minX, accuracy: 0.5)
        XCTAssertGreaterThan(column.lines[1].baseline.x, column.lines[0].baseline.x + 10)
        let letter = try XCTUnwrap(layout.selectionRects(for: 0..<1, onPage: 0).first)
        XCTAssertGreaterThanOrEqual(letter.minX, column.bounds.minX - 0.5)
    }

    func testEffortlessEnglishAuthoredPageBreakAndContents() throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_EFFORTLESS_ENGLISH_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_EFFORTLESS_ENGLISH_FIXTURE to the original EPUB")
        }
        let book = FileLayoutBook(source: .archive(try Archive(file: URL(fileURLWithPath: path))),
                                     paths: ["text/part0000.html", "text/part0001.html"])
        for columns in [LayoutAppearance.Columns.single, .double] {
            let config = EBookLayout.Configuration(viewport: CGSize(width: 1100, height: 760),
                                                   appearance: .init(columns: columns))
            func layout(_ index: Int) throws -> EBookLayout {
                let chapter = try book.chapter(at: index)
                let images = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
                return try .paginatedSection(package: book, chapter: chapter, configuration: config, imageDimensions: images)
            }
            let front = try layout(0)
            let title = try XCTUnwrap(front.pages.indices.first { page in
                front.illustrationsToDecode(onPage: page).contains { $0.reference.path == "images/00002.jpeg" }
            })
            let copyright = try XCTUnwrap(front.pages.indices.first { page in
                front.visibleText(onPage: page).contains("is published by")
            })
            XCTAssertEqual(copyright, title + 1)
            XCTAssertNil(front.followingContinuation)

            let contents = try layout(1)
            XCTAssertNil(contents.openingLeaf)
            let source = contents.chapter.text.string as NSString
            let firstLetter = source.range(of: "Chapter 1:")
            XCTAssertNotEqual(firstLetter.location, NSNotFound)
            let page = try XCTUnwrap(contents.pageIndex(forLogicalOffset: firstLetter.location))
            XCTAssertTrue(contents.visibleText(onPage: page).contains("Chapter 1:"))
            let first = try XCTUnwrap(contents.selectionRects(for: firstLetter.location..<(firstLetter.location + 1), onPage: page).first)
            let last = try XCTUnwrap(contents.selectionRects(for: (NSMaxRange(firstLetter) - 1)..<NSMaxRange(firstLetter), onPage: page).first)
            XCTAssertGreaterThan(first.width, 2)
            XCTAssertLessThan(first.minX, last.minX)
            XCTAssertTrue(contents.pages[page].columns.contains { $0.bounds.insetBy(dx: -0.5, dy: -0.5).contains(first) })
            print("EFFORTLESS_ENGLISH columns=\(columns) titlePage=\(title + 1) copyrightPage=\(copyright + 1) contentsSectionPage=\(page + 1)")
        }
    }

    func testWhereMoneyIndexLeadingPadding() throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_WHERE_MONEY_IS_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_WHERE_MONEY_IS_FIXTURE to the unpacked EPUB directory")
        }
        let book = FileLayoutBook(source: .directory(URL(fileURLWithPath: path)),
                                  paths: ["e9781982185169/xhtml/index.xhtml"])
        let chapter = try book.chapter(at: 0)
        let entry = try XCTUnwrap(chapter.elements.first { $0.attributes["id"] == "idx1_1" })
        let css = EBookCSS(chapter: chapter, publication: book, viewport: CGSize(width: 480, height: 740))
        let authoredStyle = css.declarations(for: entry)
        XCTAssertEqual(authoredStyle["padding-left"], "0.8em")
        XCTAssertEqual(authoredStyle["text-indent"], "-0.8em")
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: CGSize(width: 480, height: 740), appearance: .init()), imageDimensions: [:])
        let start = entry.range.lowerBound
        let page = try XCTUnwrap(layout.pageIndex(forLogicalOffset: start))
        let initial = try XCTUnwrap(layout.selectionRects(for: start..<(start + 1), onPage: page).first)
        XCTAssertGreaterThan(initial.width, 2)
        XCTAssertTrue(layout.pages[page].columns.contains { $0.bounds.insetBy(dx: -0.5, dy: -0.5).contains(initial) })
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

private final class SceneProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [SVGScene] = []
    var scenes: [SVGScene] { lock.withLock { recorded } }

    func render(_ scene: SVGScene, in context: CGContext) throws {
        try SVGSystemRenderer.draw(scene, in: context)
        lock.withLock { recorded.append(scene) }
    }
}

extension LayoutTests {
    private func canvas() throws -> CGContext {
        let context = try XCTUnwrap(CGContext(data: nil, width: 240, height: 240, bitsPerComponent: 8,
            bytesPerRow: 960, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: 240)
        context.scaleBy(x: 1, y: -1)
        return context
    }

    func testSharedFixedAndInlineSVG() throws {
        let size = CGSize(width: 240, height: 240)
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="240" height="240" viewBox="0 0 240 240">
        <path fill="red" fill-opacity=".5" stroke="blue" stroke-width="4" fill-rule="evenodd"
              d="M20 20H120V120H20Z M40 40H80V80H40Z"/>
        <text x="20" y="180">Book</text></svg>
        """
        for standalone in [true, false] {
            let book = try LayoutBook([svg], fixed: size, standalone: standalone)
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                                         configuration: .init(viewport: size, appearance: .init()))
            let page = EBookNativePage(layout: layout, index: 0, fillsPaper: false)
            let renderer = SystemPageRenderer()
            let target = try canvas(), original = try canvas(), normal = try canvas()
            let probe = SceneProbe()
            EBookSVGReplay.$draw.withValue(probe.render) { renderer.draw(page, in: target) }
            EBookSVGReplay.$draw.withValue({ _, _ in throw SVGError.unsupported("test") }) {
                renderer.draw(page, in: original)
            }
            renderer.draw(page, in: normal)
            XCTAssertEqual(probe.scenes.count, 1)
            guard case .push(let instance, _) = probe.scenes.first?.commands.first else {
                return XCTFail("Missing publication artwork")
            }
            XCTAssertEqual(instance.source, "0")
            XCTAssertEqual(memcmp(target.data!, original.data!, 960 * 240), 0)
            XCTAssertEqual(memcmp(target.data!, normal.data!, 960 * 240), 0)
            XCTAssertNotNil(layout.fixedTextPoint(for: 0, onPage: 0))
        }
    }

    func testSharedSVGAssetViewports() throws {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
        <defs><linearGradient id="g"><stop stop-color="red"/><stop offset="1" stop-color="blue"/></linearGradient></defs>
        <rect width="100" height="100" fill="url(#g)"/></svg>
        """
        let book = try LayoutBook([], images: ["art.svg": Data(svg.utf8)])
        let images = EBookSVGImages(publication: book)
        let probe = SceneProbe()
        let context = try canvas()
        EBookSVGReplay.$draw.withValue(probe.render) {
            for width in [100, 200, 100] {
                XCTAssertTrue(images.draw(.init(path: "art.svg"), in: CGRect(x: 10, y: 20, width: width, height: 100),
                                          context: context, svgImageElement: false))
            }
        }
        XCTAssertEqual(probe.scenes.map { $0.bounds.size.width }, [100, 200, 100])
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(bytes[30 * 4 + 3], 0)
        XCTAssertGreaterThan(bytes[40 * 960 + 20 * 4], 180)
        XCTAssertGreaterThan(bytes[40 * 960 + 140 * 4 + 2], 180)
    }
}

extension LayoutTests {
    func testSVGUseProvenanceAndCancellation() throws {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 240">
          <defs><path id="tile" d="M0 0 H40 V40 H0Z"/></defs>
          <use href="#tile" x="20" y="20"/><use href="#tile" x="100" y="100"/>
        </svg>
        """
        let size = CGSize(width: 240, height: 240)
        let book = try LayoutBook([svg], fixed: size, standalone: true)
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                                     configuration: .init(viewport: size, appearance: .init()))
        let page = EBookNativePage(layout: layout, index: 0, fillsPaper: false)
        let renderer = SystemPageRenderer()
        let probe = SceneProbe(), target = try canvas(), cancelled = try canvas()
        EBookSVGReplay.$draw.withValue(probe.render) { renderer.draw(page, in: target) }
        let instances = probe.scenes.compactMap { scene -> SVGInstance? in
            guard case .push(let instance, _) = scene.commands.first else { return nil }
            return instance
        }
        XCTAssertEqual(instances.count, 2)
        XCTAssertEqual(instances.first?.node, instances.last?.node)
        XCTAssertNotEqual(instances.first?.useChain, instances.last?.useChain)
        EBookSVGReplay.$draw.withValue({ _, _ in throw CancellationError() }) {
            renderer.draw(page, in: cancelled)
        }
        // Fixed pages always paint a white backdrop, even without the reader's paper.
        let red = 30 * 960 + 30 * 4
        XCTAssertEqual(target.data!.load(fromByteOffset: red, as: UInt8.self), 0)
        XCTAssertEqual(cancelled.data!.load(fromByteOffset: red, as: UInt8.self), 255)
    }

    func testBookSVGAssetsRespectPublicationAndFragment() throws {
        let context = try canvas()
        let probe = SceneProbe()
        for color in ["red", "blue"] {
            let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 100">
              <view id="right" viewBox="100 0 100 100"/>
              <rect width="100" height="100" fill="\(color)"/>
              <rect x="100" width="100" height="100" fill="lime"/>
            </svg>
            """
            let images = EBookSVGImages(publication: try LayoutBook([], images: ["same.svg": Data(svg.utf8)]))
            let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
            EBookSVGReplay.$draw.withValue(probe.render) {
                XCTAssertTrue(images.draw(.init(path: "same.svg"), in: CGRect(x: 0, y: 0, width: 200, height: 100),
                                          context: context, svgImageElement: false))
                XCTAssertEqual(bytes[20 * 960 + 20 * 4 + (color == "red" ? 0 : 2)], 255)
                XCTAssertTrue(images.draw(.init(path: "same.svg", fragment: "right"),
                                          in: CGRect(x: 0, y: 0, width: 100, height: 100),
                                          context: context, svgImageElement: false))
                XCTAssertEqual(bytes[20 * 960 + 20 * 4 + 1], 255)
            }
        }
    }
}

extension LayoutTests {
    func testPackagedSVGFilterURLRetainsStylesheetIndices() throws {
        for quote in ["'", "\"", ""] {
            let prefix = "opacity(.5) grayscale(.2) "
            let token = "url(\(quote)../art/画.svg#paint\(quote)) "
            let filter = prefix + token + "brightness(1)"
            let rest = filter.dropFirst(prefix.count)
            let address = try XCTUnwrap(EBookCSS.address(in: rest))
            XCTAssertEqual(address.url, "../art/画.svg#paint")
            XCTAssertEqual(address.rest, "brightness(1)")
            XCTAssertEqual(address.rest.startIndex, filter.index(filter.startIndex, offsetBy: prefix.count + token.count))
        }
    }
}
