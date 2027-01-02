@_spi(Reader) import EBookRendering
@testable @_spi(Reader) import EBookSystemRenderer
@_spi(Reader) import EBookRenderer
@testable @_spi(Reader) import EBookLayout
import Metal
import enum GraphicsCoreHB.HBLineHeight
import QuartzCore
@_spi(EBook) import MVG
import SVG
import MVGCG
import EBookStyles
import PDFKit
import class PDFCore.PDFDocumentRef
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import XCTest
import zlib
@_spi(Reader) import EBook

/// No Reader models or format-specific publication objects participate in layout.
private struct LayoutBook: ChapterFlowPublication {
    let chapterOpenings = EBookChapterOpenings()
    let decodedImages = EBookDecodedImages()
    let language: String? = "en"
    var readingDirection: String? = nil
    let spine: [ChapterModel.SpineItem]
    let chapters: [ParsedChapter]
    var chapterStyles: any ChapterStyleSupport.Type { TestStyles.self }

    let images: [String: Data]
    var coverReferences: [EBookReference] = []
    var testFonts: [String: Data] = [:]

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
                             fixedMarkup: fixed != nil, fixedPageSize: fixed.map { .init(width: $0.width, height: $0.height) })
            return builder.finish(spineIndex: index, packageSteps: items[index].cfiSteps, imagePage: nil,
                                  fixedMarkup: fixed != nil, fixedPageSize: fixed.map { .init(width: $0.width, height: $0.height) })
        }
    }

    var onChapterRead: (@Sendable (Int) -> Void)?
    func chapter(at index: Int) throws -> ParsedChapter {
        onChapterRead?(index)
        return chapters[index]
    }
    func isSVGImage(_ reference: EBookReference) -> Bool { images[reference.path] != nil }
    func data(for reference: EBookReference, limit: Int) throws -> Data? {
        guard let data = images[reference.path], data.count <= limit else { return nil }
        return data
    }
    func fontData(for reference: EBookReference, limit: Int) throws -> Data? {
        guard let data = testFonts[reference.path], data.count <= limit else { return nil }
        return data
    }
    func styleResource(_ href: String, from source: String) -> EBookReference? {
        testFonts[href] == nil ? nil : .init(path: href)
    }
    func stylesheet(for reference: EBookReference, limit: Int) throws -> String? { nil }
}

extension LayoutTests {
    private func fixedFixture(_ name: String, page: String) throws -> EBookLayout {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "epub", subdirectory: "Fixtures"))
        let book = try FileLayoutBook(source: .archive(Archive(file: url)), paths: [page],
                                      fixed: CGSize(width: 120, height: 80))
        var appearance = LayoutAppearance()
        appearance.fixedZoom = .actualSize
        return try EBookLayout(package: book, chapter: book.chapter(at: 0),
                               configuration: .init(viewport: .init(width: 140, height: 100), appearance: appearance))
    }

    private func rgba(_ width: Int, _ height: Int, draw: (CGContext) throws -> Void) throws -> [UInt8] {
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: color, bitmapInfo: info))
        try draw(context)
        let data = try XCTUnwrap(context.data)
        return Array(UnsafeRawBufferPointer(start: data, count: width * height * 4))
    }

    private func rgba(_ image: CGImage) throws -> [UInt8] {
        try rgba(image.width, image.height) {
            $0.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
    }

    private func assertFixedPixels(_ first: [UInt8], _ second: [UInt8], label: String) {
        guard first.count == second.count, !first.isEmpty else { return XCTFail(label) }
        var total = 0
        var outliers = 0
        for offset in stride(from: 0, to: first.count, by: 4) {
            var peak = 0
            for channel in 0..<4 {
                let error = abs(Int(first[offset + channel]) - Int(second[offset + channel]))
                total += error
                peak = max(peak, error)
            }
            if peak > 32 { outliers += 1 }
        }
        let mean = Double(total) / Double(first.count)
        let fraction = Double(outliers) / Double(first.count / 4)
        print("EBook fixed page \(label) mean=\(mean) outliers=\(fraction)")
        XCTAssertLessThan(mean, 3, label)
        XCTAssertLessThan(fraction, 0.055, label)
    }

    @MainActor
    func testFixedPageSharedSnapshots() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let metal = FixedPageMetalRenderer(renderer: try MVGRenderer(device: device))
        let system = SystemPageRenderer()
        let samples = [
            ("static-svg", "page.svg", CGPoint(x: 37, y: 33), [32, 64, 192, 255]),
            ("raster-image", "page.xhtml", CGPoint(x: 37, y: 33), [16, 160, 80, 255])
        ]
        for (name, page, probe, color) in samples {
            // Nothing from the publication or live layout is required after this block.
            let (full, cropped, native): (EBookFixedPageSnapshot, EBookFixedPageSnapshot, [UInt8]) = try {
                let layout = try fixedFixture(name, page: page)
                let nativePage = EBookNativePage(layout: layout, index: 0)
                let full = try XCTUnwrap(EBookFixedPageSnapshot(nativePage), name)
                let crop = CGRect(x: 20, y: 15, width: 90, height: 65)
                let cropped = try XCTUnwrap(EBookFixedPageSnapshot(nativePage, crop: crop, pixelsPerPoint: 2), name)
                let local = CGPoint(x: probe.x - crop.minX, y: probe.y - crop.minY)
                let destination = EBookChapter.Link.web(try XCTUnwrap(URL(
                    string: name == "static-svg" ? "https://example.invalid/svg" : "https://example.invalid/image")))
                XCTAssertEqual(full.link(at: probe), destination, name)
                XCTAssertEqual(cropped.link(at: local), destination, name)
                XCTAssertNil(cropped.link(at: CGPoint(x: -1, y: 1)), name)
                XCTAssertEqual(full.imagePoint(at: probe), layout.imagePoint(at: probe.bookPoint, onPage: 0), name)
                XCTAssertEqual(cropped.imagePoint(at: local), full.imagePoint(at: probe), name)
                let empty = CGPoint(x: 4, y: 4)
                XCTAssertNil(full.imagePoint(at: empty), name)
                if name == "static-svg" {
                    for point in [CGPoint(x: 16, y: 16), CGPoint(x: 65, y: 50), CGPoint(x: 40, y: 69)] {
                        XCTAssertNil(full.link(at: point), "clip, even-odd hole or top-level occlusion")
                        XCTAssertNil(layout.graphicalLink(at: point.bookPoint, onPage: 0))
                    }
                }
                XCTAssertEqual(full.link(at: probe), layout.graphicalLink(at: probe.bookPoint, onPage: 0), name)
                let native = try rgba(140, 100) { context in
                    context.translateBy(x: 0, y: 100)
                    context.scaleBy(x: 1, y: -1)
                    system.draw(nativePage, in: context)
                }
                return (full, cropped, native)
            }()
            for snapshot in [full, cropped] {
                let direct = try await EBookFixedPageRenderer(system: { try system.render($0) }).render(snapshot)
                guard case .system = direct.path else { return XCTFail("Default path changed") }
                let systemBytes = try rgba(direct.output)
                if snapshot.pixelsPerPoint == 1 { assertFixedPixels(systemBytes, native, label: "\(name) native") }
                let accelerated = try await EBookFixedPageRenderer(system: { try system.render($0) },
                                                                     mvg: metal.render).render(snapshot)
                guard case .mvg = accelerated.path else { return XCTFail("Unexpected fallback for \(name)") }
                let metalBytes = try rgba(accelerated.output)
                let scale = snapshot.pixelsPerPoint
                let offset = (Int((probe.y - snapshot.crop.minY) * scale) * direct.output.width +
                              Int((probe.x - snapshot.crop.minX) * scale)) * 4
                for result in [systemBytes, metalBytes] {
                    for channel in 0..<4 { XCTAssertEqual(Int(result[offset + channel]), color[channel], accuracy: 1, name) }
                }
                assertFixedPixels(systemBytes, metalBytes, label: "\(name) \(scale)× system/Metal")
            }
        }
    }

    @MainActor
    func testFixedPageBudgetFallbackRepaintsWholeSnapshot() async throws {
        let layout = try fixedFixture("raster-image", page: "page.xhtml")
        let snapshot = try XCTUnwrap(EBookFixedPageSnapshot(EBookNativePage(layout: layout, index: 0)))
        let budget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 1024, inFlight: 1)
        let metal = FixedPageMetalRenderer(renderer: try MVGRenderer(device: XCTUnwrap(MTLCreateSystemDefaultDevice()),
                                                                     budget: budget))
        let system = SystemPageRenderer()
        let renderer = EBookFixedPageRenderer(system: { try system.render($0) }, mvg: metal.render)
        let result = try await renderer.render(snapshot)
        guard case .fallback(.budget) = result.path else { return XCTFail("Expected an actual MVG budget failure") }
        XCTAssertEqual(try rgba(result.output), try rgba(system.render(snapshot)))
    }

    func testFixedPageSnapshotRejectsMissingImages() throws {
        let viewport = CGSize(width: 120, height: 80)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "raster-image", withExtension: "epub", subdirectory: "Fixtures"))
        let source = try FileLayoutBook(source: .archive(Archive(file: url)), paths: ["page.xhtml"], fixed: viewport)
        for sampling in ["auto", "pixelated", "crisp-edges", "smooth"] {
            let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="120" height="80">
            <image xlink:href="panels.png" width="96" height="64" style="image-rendering:\(sampling)"/></svg>
            """
            let chapter = try source.chapter(at: 0) { _ in Data(svg.utf8) }
            let layout = try EBookLayout(package: source, chapter: chapter,
                                         configuration: .init(viewport: viewport.bookSize, appearance: .init()))
            let page = EBookNativePage(layout: layout, index: 0)
            XCTAssertNotNil(layout.imagePoint(at: .init(x: 48, y: 32), onPage: 0), sampling)
            XCTAssertEqual(try EBookFixedPageSnapshot(page) != nil, sampling == "auto", sampling)
        }
        do {
            let book = try LayoutBook(["<img alt=\"Missing\" src=\"absent.png\"/>"], fixed: viewport)
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                                         configuration: .init(viewport: viewport.bookSize, appearance: .init()))
            XCTAssertNil(try EBookFixedPageSnapshot(EBookNativePage(layout: layout, index: 0)))
        }
    }

    @MainActor
    func testHorizontalTextPageSnapshots() async throws {
        let size = CGSize(width: 420, height: 330)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "horizontal-text", withExtension: "epub",
                                                  subdirectory: "Fixtures"))
        let book = try FileLayoutBook(source: .archive(Archive(file: url)), paths: ["chapter.xhtml"])
        let chapter = try book.chapter(at: 0)
        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let metal = FixedPageMetalRenderer(renderer: try MVGRenderer(device: device))
        let render = EBookTextPageRenderer(system: { try system.render($0) }, mvg: metal.render)
        let source = chapter.text.string as NSString
        func range(_ string: String) throws -> Range<Int> {
            try XCTUnwrap(Range(source.range(of: string, options: .literal)))
        }
        let selection = try range("office opens at dawn. Cafe\u{301} lights")
        let spoken = try range("Hear the harbor bells and watch the lanterns.")
        let next = try range("The next sentence stays readable.")
        let (full, cropped, unspoken, advanced, legacy): (EBookTextPageSnapshot, EBookTextPageSnapshot,
            EBookTextPageSnapshot, EBookTextPageSnapshot, [UInt8]) = try {
            let layout = try EBookLayout(package: book, chapter: chapter,
                                         configuration: .init(viewport: size.bookSize, appearance: .init()))
            func page(speaking range: Range<Int>?) -> EBookNativePage {
                let highlights: [EBookLayout.Highlight] = range.map { [.init(markID: nil, range: $0, color: .blue)] } ?? []
                return .init(layout: layout, index: 0, selection: selection, highlights: highlights)
            }
            let native = page(speaking: spoken)
            let full = try XCTUnwrap(EBookTextPageSnapshot(native))
            let crop = CGRect(x: 20, y: 20, width: 360, height: 260)
            let cropped = try XCTUnwrap(EBookTextPageSnapshot(native, crop: crop, pixelsPerPoint: 2))
            let unspoken = try XCTUnwrap(EBookTextPageSnapshot(page(speaking: nil)))
            let advanced = try XCTUnwrap(EBookTextPageSnapshot(page(speaking: next)))
            XCTAssertEqual(full.selectionRange, selection)
            XCTAssertEqual(full.selectionRects, layout.selectionRects(for: selection, onPage: 0).map(\.platformRect))
            XCTAssertFalse(full.selectionRects.isEmpty)
            XCTAssertEqual(full.selectionCFI, chapter.selector(for: selection))
            let cfi = try XCTUnwrap(full.selectionCFI)
            XCTAssertEqual(chapter.logicalRange(for: cfi), selection)
            let startCFI = try XCTUnwrap(full.pageStartCFI)
            XCTAssertEqual(chapter.logicalPoint(for: startCFI, affinity: .after),
                           layout.logicalRange(onPage: 0)?.lowerBound)
            XCTAssertEqual(cropped.pageStartCFI, startCFI)
            XCTAssertEqual(cropped.selectionCFI, cfi)
            XCTAssertEqual(cropped.selectionRects,
                           full.selectionRects.map { $0.intersection(crop) }.filter { !$0.isEmpty }
                               .map { $0.offsetBy(dx: -crop.minX, dy: -crop.minY) })
            XCTAssertEqual(full.highlightRects, [layout.selectionRects(for: spoken, onPage: 0).map(\.platformRect)])
            XCTAssertEqual(advanced.highlightRects, [layout.selectionRects(for: next, onPage: 0).map(\.platformRect)])
            XCTAssertEqual(advanced.selectionCFI, cfi)
            XCTAssertTrue(unspoken.highlightRects.isEmpty)
            let narrower = try EBookLayout(package: book, chapter: chapter,
                                           configuration: .init(viewport: .init(width: 290, height: 330),
                                                                appearance: .init()))
            let resolved = try XCTUnwrap(chapter.logicalRange(for: cfi))
            let reflowed = try XCTUnwrap(EBookTextPageSnapshot(.init(layout: narrower, index: 0, selection: resolved)))
            XCTAssertEqual(reflowed.selectionCFI, cfi)
            XCTAssertNotEqual(reflowed.selectionRects, full.selectionRects)
            let legacy = try rgba(Int(size.width), Int(size.height)) { canvas in
                canvas.translateBy(x: 0, y: size.height)
                canvas.scaleBy(x: 1, y: -1)
                system.draw(native, in: canvas)
            }
            return (full, cropped, unspoken, advanced, legacy)
        }()

        let defaultRenderer = EBookTextPageRenderer(system: { try system.render($0) })
        let defaultResult = try await defaultRenderer.render(full)
        guard case .system = defaultResult.path else { return XCTFail("System should be the default") }
        let base = try rgba(defaultResult.output)
        assertFixedPixels(base, legacy, label: "horizontal text native")
        let width = Int(size.width), height = Int(size.height)
        func editedPixels(_ first: [UInt8], _ second: [UInt8], in rects: [CGRect]) -> Int {
            var count = 0
            for y in 0..<height {
                for x in 0..<width {
                    let offset = (y * width + x) * 4
                    guard first[offset..<(offset + 4)] != second[offset..<(offset + 4)] else { continue }
                    XCTAssertTrue(rects.contains { $0.insetBy(dx: -1, dy: -1)
                        .contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) })
                    count += 1
                }
            }
            return count
        }
        let unchanged = try rgba(system.render(unspoken))
        let unspokenMetal = try await render.render(unspoken)
        guard case .mvg = unspokenMetal.path else { return XCTFail("Unexpected horizontal text fallback") }
        let unchangedMetal = try rgba(unspokenMetal.output)
        for snapshot in [full, cropped, advanced] {
            let comparison = try await render.render(snapshot)
            guard case .mvg = comparison.path else { return XCTFail("Unexpected horizontal text fallback") }
            let metalBytes = try rgba(comparison.output)
            assertFixedPixels(try rgba(system.render(snapshot)), metalBytes,
                              label: "horizontal text \(snapshot.pixelsPerPoint)× system/Metal")
            if snapshot.crop == full.crop {
                XCTAssertGreaterThan(editedPixels(metalBytes, unchangedMetal, in: snapshot.highlightRects.flatMap { $0 }), 0)
            }
        }
        XCTAssertGreaterThan(editedPixels(base, unchanged, in: full.highlightRects.flatMap { $0 }), 0)
        XCTAssertGreaterThan(editedPixels(try rgba(system.render(advanced)), unchanged,
                                          in: advanced.highlightRects.flatMap { $0 }), 0)
        let constrained = try MVGRenderer(device: device, budget: MVGBudget(cpuBytes: 8 << 20, gpuBytes: 1024, inFlight: 1))
        let fallback = try await EBookTextPageRenderer(system: { try system.render($0) },
                                                       mvg: FixedPageMetalRenderer(renderer: constrained).render).render(full)
        guard case .fallback(.budget) = fallback.path else { return XCTFail("Expected full system fallback") }
        XCTAssertEqual(try rgba(fallback.output), base)
    }

    private func verticalSpreadBook(_ mode: String, following: String, rtl: Bool, forceBreak: Bool = false) throws -> LayoutBook {
        let boundary = forceBreak ? "page-break-before: always" : ""
        let more = String(repeating: "<p>岸边的柳树随风摇动，水面泛起细小的波纹。</p>", count: 30)
        var book = try LayoutBook([
            """
            <html xmlns="http://www.w3.org/1999/xhtml"><body style="writing-mode: \(mode)">
            <p>傍晚的渡口，最后一盏灯笼亮了。</p><p>远处升起了信号火，船只缓缓靠岸。</p></body></html>
            """,
            """
            <html xmlns="http://www.w3.org/1999/xhtml"><body style="writing-mode: \(following)">
            <p style="\(boundary)">潮水静静流过东边的栏杆。</p>\(more)</body></html>
            """
        ], standalone: true)
        book.readingDirection = rtl ? "rtl" : "ltr"
        return book
    }

    private func mixedSpreadBook(_ mode: String, rtl: Bool, forceBreak: Bool = false) throws -> LayoutBook {
        let lines = (1...48).map { "<p>第\($0)段。岸边的柳树随风摇动。</p>" }.joined()
        let boundary = forceBreak ? "page-break-before: always" : ""
        func chapter(_ body: String) -> String {
            """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><style>
            body { writing-mode: \(mode); font-size: 20px }
            aside { writing-mode: horizontal-tb; width: 228px; font-size: 16px }
            </style></head><body>\(body)</body></html>
            """
        }
        var book = try LayoutBook([
            chapter("<p>傍晚的渡口。</p><aside><p>最后一盏灯笼亮了。</p><p>远处升起了信号火。</p></aside><p>船只靠岸。</p>"),
            chapter("""
            <p style="\(boundary)">清晨。</p><aside><p>潮水静静流过东边的栏杆。</p>\(lines)</aside><p>竖排结尾。</p>
            """)
        ], standalone: true)
        book.readingDirection = rtl ? "rtl" : "ltr"
        return book
    }

    private func chapterSpread(rightToLeft: Bool, vertical: String? = nil, mixed: Bool = false) throws
        -> (leading: EBookNativePage, following: EBookNativePage) {
        let book: any ChapterFlowPublication
        if mixed, let vertical {
            book = try mixedSpreadBook(vertical, rtl: rightToLeft)
        } else if let vertical {
            book = try verticalSpreadBook(vertical, following: vertical, rtl: rightToLeft)
        } else {
            let url = try XCTUnwrap(Bundle.module.url(forResource: "cross-chapter-spread", withExtension: "epub",
                                                      subdirectory: "Fixtures"))
            book = try FileLayoutBook(source: .archive(Archive(file: url)), paths: ["dusk.xhtml", "dawn.xhtml"],
                                      readingDirection: rightToLeft ? "rtl" : "ltr")
        }
        let chapter = try book.chapter(at: 0)
        var appearance = LayoutAppearance()
        appearance.columns = .double
        let configuration = EBookLayout.Configuration(viewport: .init(width: 840, height: 330), appearance: appearance)
        let layout = try EBookLayout.paginatedSection(package: book, chapter: chapter,
                                                      configuration: configuration, imageDimensions: [:])
        let index = try XCTUnwrap(layout.pages.indices.last)
        let continuation = try XCTUnwrap(layout.pages[index].continuation)
        XCTAssertTrue(continuation.isChapterOpening)
        let firstText = chapter.text.string as NSString
        let secondText = continuation.layout.chapter.text.string as NSString
        let start = try XCTUnwrap(Range(firstText.range(of: vertical == nil ? "last lanterns" : "最后一盏"))).lowerBound
        let end = try XCTUnwrap(Range(secondText.range(of: vertical == nil ? "east rail." : "栏杆。"))).upperBound
        let leading = EBookNativePage(layout: layout, index: index, selection: start..<firstText.length)
        let following = EBookNativePage(layout: continuation.layout, index: 0,
                                               selection: 0..<end, fillsPaper: false)
        return (leading, following)
    }

    @MainActor
    func testCrossChapterSpreadSnapshots() async throws {
        let cases: [(Bool, String?, Bool)] = [
            (false, nil, false), (true, nil, false),
            (true, "vertical-rl", false), (false, "vertical-lr", false),
            (true, "vertical-rl", true), (false, "vertical-lr", true)
        ]
        for (rtl, vertical, mixed) in cases {
            let (leading, following) = try chapterSpread(rightToLeft: rtl, vertical: vertical, mixed: mixed)
            let chapter = leading.layout.chapter, next = following.layout.chapter
            let leadingSpeech = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: vertical == nil ? "signal fires" : "信号火")))
            let followingSpeech = try XCTUnwrap(Range((next.text.string as NSString).range(of: vertical == nil ? "The tide moves quietly" : "潮水静静")))
            let direction = (mixed ? "mixed " : "") + (vertical ?? (rtl ? "RTL" : "LTR"))
            try await checkSpread(leading, following, rtl: rtl, mixed: mixed, direction: direction,
                                  leadingSpeech: leadingSpeech, followingSpeech: followingSpeech)
        }
    }

    @MainActor
    func testCrossChapterScrollingVerticalTables() async throws {
        try await checkScrollingTableSpreads(horizontal: false)
    }

    @MainActor
    func testCrossChapterScrollingHorizontalTables() async throws {
        try await checkScrollingTableSpreads(horizontal: true)

        // Only one leaf may own a scroll view. Exercise both the host and the companion.
        let cells = (1...18).map { "<td>Port\($0)</td>" }.joined()
        let table = "<table><tbody><tr>\(cells)</tr></tbody></table>"
        let prose = "<p>Ships enter the harbor.</p>"
        for tableFirst in [true, false] {
            let book = try LayoutBook(tableFirst ? [table, prose] : [prose, table])
            let host = try spreadSection(book, 0)
            let next = try XCTUnwrap(host.followingContinuation).layout
            let last = try XCTUnwrap(host.pages.indices.last)
            let grid = tableFirst ? host : next
            let index = tableFirst ? last : 0
            let cell = try XCTUnwrap(grid.pages[index].table?.fragment.cells.last).source.range
            let offset = try XCTUnwrap(grid.tableScrollOffset(for: cell.lowerBound, onPage: index))
            XCTAssertGreaterThan(offset, 0)
            let text = (tableFirst ? next : host).chapter.text.string as NSString
            let word = try XCTUnwrap(Range(text.range(of: "harbor")))
            let a = tableFirst ? cell : word
            let b = tableFirst ? word : cell
            let leading = EBookNativePage(layout: host, index: last, selection: a.lowerBound..<host.chapter.text.length,
                                          tableOffset: tableFirst ? offset : 0)
            let following = EBookNativePage(layout: next, index: 0, selection: 0..<b.upperBound, fillsPaper: false,
                                            tableOffset: tableFirst ? 0 : offset)
            try await checkSpread(leading, following, rtl: false, mixed: false,
                                  direction: "nested horizontal-table-first=\(tableFirst)",
                                  leadingSpeech: a, followingSpeech: b)
        }
    }

    @MainActor
    private func checkScrollingTableSpreads(horizontal: Bool) async throws {
        for rtl in [true, false] {
            let columnOrder = rtl ? "vertical-rl" : "vertical-lr"
            let mode = horizontal ? "horizontal-tb" : columnOrder
            let label = horizontal ? "horizontal-" + (rtl ? "rtl" : "ltr") : mode
            func section(first: Bool) -> String {
                let vertical = first == rtl
                let cells = (1...18).map { vertical ? "<td>港口\($0)</td>" : "<td>Port\($0)</td>" }.joined()
                return """
                <html xmlns="http://www.w3.org/1999/xhtml"><head><style>
                body { writing-mode: \(mode); font-size: 18px }
                table { writing-mode: \(vertical ? columnOrder : "horizontal-tb"); border-collapse: collapse }
                td { border: 1px solid #356; background-color: #e4ebe8 }
                </style></head><body>\(first ? "<p>港口清单。</p>" : "")
                <table><tbody><tr>\(cells)</tr></tbody></table>\(first ? "" : "<p>清单结束。</p>")</body></html>
                """
            }
            var book = try LayoutBook([section(first: true), section(first: false)], standalone: true)
            book.readingDirection = rtl ? "rtl" : "ltr"
            let host = try spreadSection(book, 0)
            let last = try XCTUnwrap(host.pages.indices.last)
            let opening = try XCTUnwrap(host.followingContinuation, mode)
            let next = opening.layout
            let direct = try spreadSection(book, 1)
            XCTAssertEqual(direct.openingLeaf, opening.frame)
            XCTAssertEqual(host.positionPageCenters(onPage: last).map { $0 > 0.5 }, [rtl, !rtl])
            XCTAssertEqual(direct.positionPageCenters(onPage: 0).map { $0 > 0.5 }, [!rtl])
            let first = try XCTUnwrap(host.pages[last].table)
            let second = try XCTUnwrap(next.pages[0].table)
            XCTAssertTrue(first.needsScroll && second.needsScroll)
            XCTAssertEqual(first.needsVerticalScroll, rtl)
            XCTAssertEqual(second.needsHorizontalScroll, rtl)
            XCTAssertEqual(host.writingMode == .horizontal, horizontal)
            XCTAssertEqual(next.writingMode, host.writingMode)
            XCTAssertEqual(second.frame, direct.pages[0].table?.frame)
            guard direct.pages.count > 1 else { return XCTFail("Missing prose after the opening table") }
            XCTAssertEqual(direct.positionPageCenters(onPage: 1).map { $0 > 0.5 }, [rtl])
            let start = try XCTUnwrap(first.fragment.cells.first).source.range.lowerBound
            let end = try XCTUnwrap(second.fragment.cells.last).source.range.upperBound
            var previous: EBookTextSpreadSnapshot?
            var previousCells = [0, 0]
            for (i, j) in [(0, 0), (9, 0), (9, 17), (17, 9)] {
                let a = try XCTUnwrap(first.fragment.cells.dropFirst(i).first).source.range
                let b = try XCTUnwrap(second.fragment.cells.dropFirst(j).first).source.range
                let x = try XCTUnwrap(host.tableScrollOffset(for: a.lowerBound, onPage: last))
                let y = try XCTUnwrap(next.tableScrollOffset(for: b.lowerBound, onPage: 0))
                XCTAssertEqual(direct.tableScrollOffset(for: b.lowerBound, onPage: 0), y)
                let leading = EBookNativePage(layout: host, index: last, selection: start..<host.chapter.text.length,
                                              tableOffset: x)
                let following = EBookNativePage(layout: next, index: 0, selection: 0..<end, fillsPaper: false,
                                                tableOffset: y)
                let spread = try XCTUnwrap(EBookTextSpreadSnapshot(leading: leading, following: following))
                if let previous {
                    XCTAssertEqual(previous.chapterSelection?.start.cfi, spread.chapterSelection?.start.cfi)
                    XCTAssertEqual(previous.chapterSelection?.end.cfi, spread.chapterSelection?.end.cfi)
                    for k in 0...1 {
                        let old = previous.leaves[k], new = spread.leaves[k]
                        XCTAssertEqual(old.frame, new.frame)
                        XCTAssertEqual(old.tableViewport?.offset != new.tableViewport?.offset, previousCells[k] != [i, j][k])
                        if old.tableViewport?.offset == new.tableViewport?.offset {
                            XCTAssertEqual(old.selectionRects, new.selectionRects)
                        }
                    }
                }
                previousCells = [i, j]
                previous = spread
                if i == 0 {
                    // Both selection endpoints are scrolled out of sight.
                    let tail = try XCTUnwrap(first.fragment.cells.last).source.range.lowerBound
                    let head = try XCTUnwrap(second.fragment.cells.first).source.range.upperBound
                    let hidden = try XCTUnwrap(EBookTextSpreadSnapshot(
                        leading: EBookNativePage(layout: host, index: last, selection: tail..<host.chapter.text.length),
                        following: EBookNativePage(layout: next, index: 0, selection: 0..<head,
                                                   tableOffset: try XCTUnwrap(next.tableScrollOffset(for: end - 1, onPage: 0)))))
                    XCTAssertTrue(hidden.leaves.allSatisfy { $0.selectionRects.isEmpty })
                    XCTAssertEqual(hidden.chapterSelection?.start.offset, tail)
                    XCTAssertEqual(hidden.chapterSelection?.end.offset, head)
                }
                try await checkSpread(leading, following, rtl: rtl, mixed: false, direction: "nested \(label) \(i)-\(j)",
                                      leadingSpeech: a, followingSpeech: b)
                if i == 17 { try await checkSpreadFallback(leading: leading, following: following) }
            }
        }
    }

    @MainActor
    func testCrossChapterVerticalTables() async throws {
        try await checkOrdinaryTableSpreads(horizontal: false)
    }

    @MainActor
    func testCrossChapterHorizontalTables() async throws {
        try await checkOrdinaryTableSpreads(horizontal: true)
    }

    @MainActor
    private func checkOrdinaryTableSpreads(horizontal: Bool) async throws {
        for rtl in [false, true] {
            for count in [2, 26] {
                let mode = horizontal ? "horizontal-tb" : (rtl == (count == 26) ? "vertical-rl" : "vertical-lr")
                let label = horizontal ? (rtl ? "horizontal-rtl" : "horizontal-ltr") : mode
                let rows = (1...count).map { "<tr><td id='dock-\($0)'>码头\($0)</td><td>货物\($0)</td></tr>" }.joined()
                let table = "<table><thead><tr><th>编号</th><th>物资</th></tr></thead><tbody>\(rows)</tbody></table>"
                func section(_ content: String) -> String {
                    """
                    <html xmlns="http://www.w3.org/1999/xhtml"><head><style>
                    body { writing-mode: \(mode); font-size: 18px } th { background-color: #e4ebe8 }
                    </style></head><body>\(content)</body></html>
                    """
                }
                var book = try LayoutBook([section("<p>港口。</p>" + table),
                                           section((count == 2 ? "<p>清单。</p>" : "") + table + "<p>结束。</p>")],
                                          standalone: true)
                book.readingDirection = rtl ? "rtl" : "ltr"
                let host = try spreadSection(book, 0)
                let last = try XCTUnwrap(host.pages.indices.last)
                let opening = try XCTUnwrap(host.followingContinuation, "\(mode) rows=\(count)")
                let next = opening.layout
                let direct = try spreadSection(book, 1)
                XCTAssertEqual(direct.openingLeaf, opening.frame)
                XCTAssertEqual(host.positionPageCenters(onPage: last).map { $0 > 0.5 }, [rtl, !rtl])
                XCTAssertEqual(host.positionPageCenters(onPage: last, includesContinuation: false).count, 1)
                XCTAssertEqual(direct.positionPageCenters(onPage: 0).map { $0 > 0.5 }, [!rtl])
                XCTAssertEqual(host.bookmarkLeaves(onPage: last).count, 1)
                XCTAssertEqual(host.writingMode == .horizontal, horizontal)
                XCTAssertEqual(next.writingMode, host.writingMode)
                if count == 26 {
                    for layout in [host, next, direct] {
                        var docks: [String] = []
                        for (index, page) in layout.pages.enumerated() {
                            guard let table = page.table else { continue }
                            XCTAssertFalse(table.needsScroll)
                            let range = try XCTUnwrap(layout.logicalRange(onPage: index))
                            for cell in table.fragment.cells {
                                if cell.repeatHeading {
                                    XCTAssertLessThanOrEqual(cell.source.range.upperBound, range.lowerBound)
                                } else if cell.source.id?.hasPrefix("dock-") == true {
                                    let value = (layout.chapter.text.string as NSString).substring(with: NSRange(cell.source.range))
                                    docks.append(value.trimmingCharacters(in: .whitespacesAndNewlines))
                                    let cfi = try XCTUnwrap(layout.chapter.pointSelector(at: cell.source.range.lowerBound,
                                                                                         affinity: .after))
                                    XCTAssertEqual(layout.pageIndex(forSelector: cfi), index)
                                }
                            }
                        }
                        XCTAssertEqual(docks, (1...count).map { "码头\($0)" })
                    }
                    XCTAssertTrue(host.pages[last].table?.fragment.cells.contains { $0.repeatHeading } == true)
                    XCTAssertNotNil(next.pages[0].table)
                    XCTAssertEqual(next.pages[0].table?.frame, direct.pages[0].table?.frame)
                    XCTAssertGreaterThan(direct.pages.filter { $0.table != nil }.count, 1)
                    XCTAssertEqual(direct.positionPageCenters(onPage: 1).map { $0 > 0.5 }, [rtl])
                } else {
                    XCTAssertEqual(host.pages[last].inlineTables.count, 1)
                    XCTAssertEqual(next.pages[0].inlineTables.count, 1)
                    if horizontal {
                        let grid = try XCTUnwrap(next.pages[0].inlineTables.first)
                        XCTAssertTrue(opening.frame.contains(grid.frame))
                        XCTAssertEqual(direct.pages[0].inlineTables.first?.frame, grid.frame)
                        let source = next.chapter.text.string as NSString
                        for word in ["清单", "结束"] {
                            let range = try XCTUnwrap(Range(source.range(of: word)))
                            let rect = try XCTUnwrap(next.selectionRects(for: range, onPage: 0).first)
                            XCTAssertTrue(opening.frame.contains(rect))
                            if word == "清单" { XCTAssertLessThanOrEqual(rect.maxY, grid.frame.minY) }
                            else { XCTAssertGreaterThanOrEqual(rect.minY, grid.frame.maxY) }
                        }
                    }
                }
                let a = try XCTUnwrap(Range((host.chapter.text.string as NSString).range(of: "码头\(count)")))
                let b = try XCTUnwrap(Range((next.chapter.text.string as NSString).range(of: "货物1")))
                XCTAssertEqual(host.pageIndex(forLogicalOffset: a.lowerBound), last)
                XCTAssertEqual(direct.pageIndex(forLogicalOffset: b.lowerBound), 0)
                let leading = EBookNativePage(layout: host, index: last, selection: a.lowerBound..<host.chapter.text.length)
                let following = EBookNativePage(layout: next, index: 0, selection: 0..<b.upperBound, fillsPaper: false)
                try await checkSpread(leading, following, rtl: rtl, mixed: false, direction: "table\(count) \(label)",
                                      leadingSpeech: a, followingSpeech: b)
                try await checkSpreadFallback(leading: leading, following: following)
            }
        }
    }

    @MainActor
    private func checkSpread(_ leading: EBookNativePage, _ following: EBookNativePage, rtl: Bool,
                             mixed: Bool, direction: String, leadingSpeech: Range<Int>, followingSpeech: Range<Int>) async throws {
        let chapter = leading.layout.chapter, next = following.layout.chapter
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let system = SystemPageRenderer()
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let coordinator = EBookTextSpreadRenderer(system: { try system.render($0) }, mvg: metal.render)
        func page(_ native: EBookNativePage, speaking range: Range<Int>?) -> EBookNativePage {
            let marks: [EBookLayout.Highlight] = range.map { [.init(markID: nil, range: $0, color: .blue)] } ?? []
            return .init(layout: native.layout, index: native.index, selection: native.selection,
                         highlights: marks, fillsPaper: native.fillsPaper,
                         tableOffset: Double(native.tableViewport?.offset ?? 0))
        }
        let readingFirst = page(leading, speaking: leadingSpeech)
        let readingNext = page(following, speaking: followingSpeech)
        let full = try XCTUnwrap(EBookTextSpreadSnapshot(leading: readingFirst, following: following))
        let advanced = try XCTUnwrap(EBookTextSpreadSnapshot(leading: leading, following: readingNext))
        let unspoken = try XCTUnwrap(EBookTextSpreadSnapshot(leading: leading, following: following))
        XCTAssertNil(try EBookTextSpreadSnapshot(leading: following, following: leading))
        XCTAssertEqual(full.leaves.map(\.spineIndex), [0, 1])
        let first = full.leaves[0], second = full.leaves[1]
        XCTAssertTrue(first.frame.intersection(second.frame).isEmpty)
        XCTAssertEqual(first.frame.midX > second.frame.midX, rtl)
        let physicalLeft = rtl ? second.frame : first.frame, physicalRight = rtl ? first.frame : second.frame
        XCTAssertNil(full.locate(CGPoint(x: (physicalLeft.maxX + physicalRight.minX) / 2, y: first.frame.midY)))
        XCTAssertNil(full.locate(CGPoint(x: -1, y: first.frame.midY)))
        let selection = try XCTUnwrap(full.chapterSelection)
        XCTAssertEqual(selection.start.spineIndex, 0)
        XCTAssertEqual(selection.end.spineIndex, 1)
        XCTAssertEqual(selection.start.offset, leading.selection?.lowerBound)
        XCTAssertEqual(selection.end.offset, following.selection?.upperBound)
        XCTAssertEqual(chapter.logicalPoint(for: selection.start.cfi, affinity: .after), selection.start.offset)
        XCTAssertEqual(next.logicalPoint(for: selection.end.cfi, affinity: .before), selection.end.offset)
        XCTAssertNil(chapter.logicalPoint(for: selection.end.cfi, affinity: .before))
        XCTAssertNil(next.logicalPoint(for: selection.start.cfi, affinity: .after))
        let crop = CGRect(x: 12.5, y: 6.5, width: 815, height: 310)
        let cropped = try XCTUnwrap(EBookTextSpreadSnapshot(leading: readingFirst, following: following,
                                                           crop: crop, pixelsPerPoint: 2))
        XCTAssertEqual(cropped.chapterSelection?.start.cfi, selection.start.cfi)
        XCTAssertEqual(cropped.chapterSelection?.end.cfi, selection.end.cfi)
        for (i, native) in [leading, following].enumerated() {
            let leaf = full.leaves[i]
            let nativeChapter = native.layout.chapter
            let range = try XCTUnwrap(native.selection)
            XCTAssertEqual(nativeChapter.logicalRange(for: try XCTUnwrap(leaf.selectionCFI)), range)
            XCTAssertEqual(nativeChapter.logicalPoint(for: try XCTUnwrap(leaf.pageStartCFI), affinity: .after),
                           native.layout.logicalRange(onPage: native.index)?.lowerBound)
            let actual: [CGRect]
            if let window = native.tableViewport, native.layout.pages[native.index].table?.needsScroll == true {
                XCTAssertEqual(leaf.tableViewport?.offset, window.offset)
                actual = native.layout.tableSelectionRects(for: range, onPage: native.index)
                    .map(window.pageRect).filter { !$0.isEmpty }.map(\.platformRect)
                let mark = try XCTUnwrap((i == 0 ? full : advanced).leaves[i].highlightRects.first?.first)
                let position = try XCTUnwrap(cropped.locate(CGPoint(x: mark.midX - crop.minX, y: mark.midY - crop.minY)))
                let local = try XCTUnwrap(position.tablePoint)
                let offset = try XCTUnwrap(native.layout.tableHit(at: local.bookPoint, onPage: native.index)).logicalOffset
                XCTAssertTrue((i == 0 ? leadingSpeech : followingSpeech).contains(offset))
                let cfi = try XCTUnwrap(nativeChapter.pointSelector(at: offset, affinity: .after))
                XCTAssertEqual(native.layout.pageIndex(forSelector: cfi), native.index)
                XCTAssertEqual(nativeChapter.logicalPoint(for: cfi, affinity: .after), offset)
            } else {
                actual = native.layout.selectionRects(for: range, onPage: native.index).map(\.platformRect)
            }
            XCTAssertEqual(leaf.selectionRects, actual.map { $0.intersection(leaf.frame) }.filter { !$0.isEmpty })
            let anchorRect = try XCTUnwrap(leaf.selectionRects.first)
            let point = CGPoint(x: anchorRect.midX, y: anchorRect.midY)
            let hit = try XCTUnwrap(cropped.locate(CGPoint(x: point.x - crop.minX, y: point.y - crop.minY)))
            XCTAssertEqual(hit.leaf.spineIndex, leaf.spineIndex)
            XCTAssertEqual(hit.leaf.pageIndex, native.index)
            XCTAssertEqual(hit.pagePoint.x, point.x, accuracy: 0.01)
            XCTAssertEqual(hit.pagePoint.y, point.y, accuracy: 0.01)
            let text = try XCTUnwrap(hit.tablePoint.map { native.layout.tableHit(at: $0.bookPoint, onPage: native.index) }
                                     ?? native.layout.hit(at: hit.pagePoint.bookPoint, onPage: hit.leaf.pageIndex))
            XCTAssertTrue(range.contains(text.logicalOffset))
        }
        XCTAssertFalse(full.leaves[0].highlightRects.flatMap { $0 }.isEmpty)
        XCTAssertTrue(full.leaves[1].highlightRects.isEmpty)
        XCTAssertTrue(advanced.leaves[0].highlightRects.isEmpty)
        XCTAssertFalse(advanced.leaves[1].highlightRects.flatMap { $0 }.isEmpty)
        if mixed {
            for (index, native) in [readingFirst, readingNext].enumerated() {
                let leaf = (index == 0 ? full : advanced).leaves[index]
                let columns = native.layout.pages[native.index].columns
                let block = try XCTUnwrap(columns.first { $0.lines.first?.mode == .horizontal })
                let verticalColumn = try XCTUnwrap(columns.first { $0.lines.first?.mode == native.layout.writingMode })
                XCTAssertEqual(block.bounds.width, 228, accuracy: 0.01)
                XCTAssertEqual(block.bounds.midX < (try XCTUnwrap(verticalColumn.lines.first)).bounds.midX, rtl)
                let mark = try XCTUnwrap(leaf.highlightRects.first?.first)
                XCTAssertTrue(block.bounds.contains(mark.bookRect))
                XCTAssertGreaterThan(mark.width, mark.height)
                let point = CGPoint(x: mark.midX, y: mark.midY)
                XCTAssertTrue(leaf.selectionRects.contains { $0.contains(point) })
                let position = try XCTUnwrap(cropped.locate(CGPoint(x: point.x - crop.minX, y: point.y - crop.minY)))
                XCTAssertEqual(position.leaf.spineIndex, index)
                let offset = try XCTUnwrap(native.layout.hit(at: position.pagePoint.bookPoint, onPage: native.index)).logicalOffset
                XCTAssertTrue((index == 0 ? leadingSpeech : followingSpeech).contains(offset))
            }
        }
        let defaultOutput = try await EBookTextSpreadRenderer(system: { try system.render($0) }).render(full)
        guard case .system = defaultOutput.path else { return XCTFail("System should be the default") }
        let systemBytes = try rgba(defaultOutput.output)
        let width = defaultOutput.output.width, height = defaultOutput.output.height
        let nativeDraw = EBookDisplayRenderer(system: system)
        let viaSheets = try rgba(width, height) { context in
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            XCTAssertTrue(nativeDraw.draw([EBookRenderSheet(page: readingFirst),
                                           EBookRenderSheet(page: following,
                                                            clip: leading.layout.pages[leading.index].continuation?.frame.platformRect)],
                                         in: context))
        }
        XCTAssertEqual(viaSheets, systemBytes)
        let legacy = try rgba(width, height) { context in
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            system.draw(readingFirst, in: context)
            context.clip(to: second.frame)
            system.draw(following, in: context)
        }
        assertFixedPixels(legacy, systemBytes, label: "\(direction) cross-chapter native")
        for snapshot in [full, cropped] {
            let result = try await coordinator.render(snapshot)
            guard case .mvg = result.path else { return XCTFail("Unexpected spread fallback") }
            assertFixedPixels(try rgba(system.render(snapshot)), try rgba(result.output),
                              label: "\(direction) cross-chapter \(snapshot.pixelsPerPoint)× system/Metal")
        }
        let silent = try await coordinator.render(unspoken)
        let advancedResult = try await coordinator.render(advanced)
        guard case .mvg = silent.path, case .mvg = advancedResult.path else { return XCTFail("Unexpected speech fallback") }
        let previousResult = try await coordinator.render(full)
        guard case .mvg = previousResult.path else { return XCTFail("Unexpected speech fallback") }
        let silentMetal = try rgba(silent.output)
        for (withSpeech, withoutSpeech, activeLeaf) in [
            (systemBytes, try rgba(system.render(unspoken)), first),
            (try rgba(system.render(advanced)), try rgba(system.render(unspoken)), advanced.leaves[1]),
            (try rgba(previousResult.output), silentMetal, first),
            (try rgba(advancedResult.output), silentMetal, advanced.leaves[1])
        ] {
            let highlights = activeLeaf.highlightRects.flatMap { $0 }
            let changed = stride(from: 0, to: withSpeech.count, by: 4).filter {
                withSpeech[$0..<($0 + 4)] != withoutSpeech[$0..<($0 + 4)]
            }
            XCTAssertFalse(changed.isEmpty)
            XCTAssertTrue(changed.allSatisfy { offset in
                let pixel = offset / 4
                let point = CGPoint(x: Double(pixel % width) + 0.5, y: Double(pixel / width) + 0.5)
                return highlights.contains { $0.insetBy(dx: -1, dy: -1).contains(point) }
            }, "Speech ink should stay on the active chapter leaf")
        }
    }

    private func spreadSection(_ book: LayoutBook, _ index: Int) throws -> EBookLayout {
        let config = EBookLayout.Configuration(viewport: .init(width: 840, height: 330),
                                                appearance: .init(columns: .double))
        return try EBookLayout.paginatedSection(package: book, chapter: book.chapter(at: index),
                                                configuration: config, imageDimensions: [:])
    }

    func testDeclaredCoverOwnsSpreadWithoutChangingLaterChapterFlow() throws {
        let image = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="120" height="180"/>"#.utf8)
        let bodies = ["<p><img src='front.svg'/></p>", "<p>Title</p>", "<p>Author</p>"]
        for path in ["0", "front.svg"] {
            var book = try LayoutBook(bodies, images: ["front.svg": image])
            book.coverReferences = [.init(path: path)]
            // Resolve the title first, like a direct jump with a cold opening cache.
            let title = try spreadSection(book, 1)
            XCTAssertNil(title.openingLeaf)
            XCTAssertEqual(title.followingContinuation?.layout.chapter.spineIndex, 2)
            let cover = try spreadSection(book, 0)
            XCTAssertNil(cover.followingContinuation)
            XCTAssertEqual(cover.positionPageCenters(onPage: 0).count, 1)
        }
        let ordinary = try LayoutBook(bodies, images: ["front.svg": image])
        XCTAssertEqual(try spreadSection(ordinary, 0).followingContinuation?.layout.chapter.spineIndex, 1)
    }

    func testVerticalChapterOpeningBoundaries() throws {
        for mode in ["vertical-rl", "vertical-lr"] {
            // Publication page progression and column progression are independent.
            let rtl = mode == "vertical-lr"
            let book = try verticalSpreadBook(mode, following: mode, rtl: rtl)
            let host = try spreadSection(book, 0)
            let opening = try XCTUnwrap(host.followingContinuation)
            let next = try spreadSection(book, 1)
            XCTAssertEqual(next.writingMode, rtl ? .verticalLeftToRight : .verticalRightToLeft)
            XCTAssertEqual(host.positionPageCenters(onPage: 0).map { $0 > 0.5 }, [rtl, !rtl])
            XCTAssertEqual(host.positionPageCenters(onPage: 0, includesContinuation: false).count, 1)
            for page in [host.pages[0], opening.layout.pages[0]] {
                let lines = page.columns.flatMap(\.lines)
                let first = try XCTUnwrap(lines.first)
                let second = try XCTUnwrap(lines.dropFirst().first)
                XCTAssertEqual(first.baseline.x > second.baseline.x, mode == "vertical-rl")
            }
            XCTAssertEqual(next.openingLeaf, opening.frame)
            XCTAssertEqual(opening.frame.midX < host.pages[0].size.width / 2, rtl)
            XCTAssertEqual(next.logicalRange(onPage: 0), opening.layout.logicalRange(onPage: 0))
            XCTAssertGreaterThan(next.pages.count, 1)
            XCTAssertEqual(next.pages.indices.map { next.visibleText(onPage: $0) }.joined(), next.chapter.text.string)
            for other in [rtl ? "vertical-rl" : "vertical-lr", "horizontal-tb", mode] {
                let separate = try verticalSpreadBook(mode, following: other, rtl: rtl, forceBreak: other == mode)
                XCTAssertNil(try spreadSection(separate, 0).followingContinuation)
                XCTAssertNil(try spreadSection(separate, 1).openingLeaf)
            }
        }
    }

    func testCrossChapterMixedOpeningContinuation() throws {
        for mode in ["vertical-rl", "vertical-lr"] {
            let rtl = mode == "vertical-lr"
            let book = try mixedSpreadBook(mode, rtl: rtl)
            let host = try spreadSection(book, 0)
            let opening = try XCTUnwrap(host.followingContinuation)
            let next = try spreadSection(book, 1)
            XCTAssertEqual(host.positionPageCenters(onPage: 0).map { $0 > 0.5 }, [rtl, !rtl])
            XCTAssertEqual(next.openingLeaf, opening.frame)
            XCTAssertEqual(next.logicalRange(onPage: 0), opening.layout.logicalRange(onPage: 0))
            XCTAssertTrue(next.pages[0].columns.allSatisfy { opening.frame.contains($0.bounds) })
            XCTAssertEqual(next.pages.indices.map { next.visibleText(onPage: $0) }.joined(), next.chapter.text.string)
            let continuation = try XCTUnwrap(next.pages.dropFirst().first)
            XCTAssertEqual(next.positionPageCenters(onPage: 1).map { $0 > 0.5 }, [rtl, !rtl])
            XCTAssertTrue(continuation.columns.allSatisfy { $0.lines.first?.mode == .horizontal })
            let start = try XCTUnwrap(next.logicalRange(onPage: 1)).lowerBound
            XCTAssertEqual(next.logicalRange(onPage: 0)?.upperBound, start)
            let cfi = try XCTUnwrap(next.chapter.pointSelector(at: start, affinity: .after))
            XCTAssertEqual(next.pageIndex(forSelector: cfi), 1)
            let separate = try mixedSpreadBook(mode, rtl: rtl, forceBreak: true)
            XCTAssertNil(try spreadSection(separate, 0).followingContinuation)
            XCTAssertNil(try spreadSection(separate, 1).openingLeaf)
        }
    }

    @MainActor
    func testCrossChapterSpreadFallsBackAsAWhole() async throws {
        for mode in [nil, "vertical-rl", "vertical-lr"] {
            let (leading, following) = try chapterSpread(rightToLeft: mode == "vertical-rl", vertical: mode)
            try await checkSpreadFallback(leading: leading, following: following)
            if let mode {
                let pair = try chapterSpread(rightToLeft: mode == "vertical-rl", vertical: mode, mixed: true)
                try await checkSpreadFallback(leading: pair.leading, following: pair.following)
            }
        }
    }

    @MainActor
    private func checkSpreadFallback(leading: EBookNativePage, following: EBookNativePage) async throws {
        let spread = try XCTUnwrap(EBookTextSpreadSnapshot(leading: leading, following: following))
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let system = SystemPageRenderer()
        let expected = try rgba(system.render(spread))
        let smallBudget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 1024, inFlight: 1)
        let constrained = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device, budget: smallBudget))
        let actual = try await EBookTextSpreadRenderer(system: { try system.render($0) },
                                                      mvg: constrained.render).render(spread)
        guard case .fallback(.budget) = actual.path else { return XCTFail("Expected a real spread allocation failure") }
        XCTAssertEqual(try rgba(actual.output), expected)

        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        // Fail either leaf after its sibling has completed. No partial result may escape.
        for readyLeaf in [spread.leading, spread.following] {
            let renderer = EBookTextSpreadRenderer(system: { try system.render($0) }, mvg: { _ in
                _ = try await metal.render(readyLeaf)
                throw EBookFallbackReason.unsupported
            })
            let result = try await renderer.render(spread)
            guard case .fallback(.unsupported) = result.path else { return XCTFail("Expected a whole-spread fallback") }
            XCTAssertEqual(try rgba(result.output), expected)
        }
    }

    private func scrollLayouts(_ fixture: String, paths: [String]) throws -> [EBookLayout] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: fixture, withExtension: "epub",
                                                  subdirectory: "Fixtures"))
        let book = try FileLayoutBook(source: .archive(Archive(file: url)), paths: paths)
        var appearance = LayoutAppearance()
        appearance.flow = .scrolled
        let configuration = EBookLayout.Configuration(viewport: .init(width: 390, height: 138), appearance: appearance)
        return try book.spine.indices.map { index in
            try EBookLayout(package: book, chapter: book.chapter(at: index), configuration: configuration)
        }
    }

    @MainActor
    private func checkScrollStrips(_ placements: [EBookTextViewportSnapshot.Placement],
                                   viewport: CGRect, alongX: Bool, label: String) async throws {
        let engine = try EBookMetalPageRenderer.makeDefault()
        let window = EBookMetalSurface(renderer: engine)
        let system = SystemPageRenderer()
        // First reverse uses the nearer of the two previous viewports. The repeat must reuse all pixels.
        let moves: [(delta: CGFloat, exposed: Int?)] = [(0, nil), (17, 34), (-9, 18), (-9, 0), (0.25, nil)]
        for (delta, exposed) in moves {
            let crop = viewport.offsetBy(dx: alongX ? delta : 0, dy: alongX ? 0 : delta)
            let view = try EBookTextViewportSnapshot(placements: placements, viewport: crop, pixelsPerPoint: 2)
            let reads = engine.statistics.readbacks
            let raster = try await window.displayFrame(.viewport(view))
            let image = try raster.systemImage()
            if let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory, device.supportsFamily(.apple4) {
                XCTAssertTrue(raster.isShared, label)
                XCTAssertEqual(engine.statistics.readbacks, reads, label)
            }
            let pixels = try rgba(image)
            let full = try rgba(await engine.render(view))
            let length = alongX ? image.width : image.height
            let breadth = alongX ? image.height : image.width
            XCTAssertEqual(window.reusedPixels, (length - (exposed ?? length)) * breadth, label)
            assertFixedPixels(try rgba(system.render(view)), pixels, label: label)
            // Compare the entire reconstructed viewport, including both sides of the join.
            XCTAssertTrue(pixels == full, "strip seam: \(label) \(delta)")
        }
        await window.releaseResources().value
        XCTAssertEqual(window.cachedBytes, 0)
        let usage = await engine.usage()
        XCTAssertEqual(usage.gpuBytes + usage.cpuBytes + usage.inFlight, 0)
    }

    @MainActor
    func testContinuousTextViewportSnapshots() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let system = SystemPageRenderer()
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let coordinator = EBookTextViewportRenderer(system: { try system.render($0) }, mvg: metal.render)
        for acrossChapter in [false, true] {
            let layouts = try acrossChapter
                ? scrollLayouts("cross-chapter-spread", paths: ["dusk.xhtml", "dawn.xhtml"])
                : scrollLayouts("horizontal-text", paths: ["chapter.xhtml"])
            let first = layouts[0]
            let last = try XCTUnwrap(first.pages.indices.last)
            let lowerPage = acrossChapter ? last : 0
            let upperPage = acrossChapter ? 0 : 1
            let following = acrossChapter ? layouts[1] : first
            let firstRange = try XCTUnwrap(first.logicalRange(onPage: lowerPage))
            let nextRange = try XCTUnwrap(following.logicalRange(onPage: upperPage))
            let lowerSelection = max(firstRange.lowerBound, firstRange.upperBound - 30)..<firstRange.upperBound
            let upperSelection = nextRange.lowerBound..<min(nextRange.upperBound, nextRange.lowerBound + 30)

            func pages(speaking chapter: Int?) throws -> [EBookNativePage] {
                try [(first, lowerPage, lowerSelection), (following, upperPage, upperSelection)].enumerated().map { side, entry in
                    let (layout, index, selection) = entry
                    let text = layout.chapter.text.string as NSString
                    let range = try XCTUnwrap(Range(text.rangeOfComposedCharacterSequence(at: selection.lowerBound)))
                    let highlights: [EBookLayout.Highlight] = chapter == side
                        ? [.init(markID: nil, range: range, color: .blue)] : []
                    return EBookNativePage(layout: layout, index: index, selection: selection, highlights: highlights)
                }
            }
            func placements(_ pages: [EBookNativePage]) throws -> [EBookTextViewportSnapshot.Placement] {
                var y: CGFloat = 0
                return try pages.map { input in
                    let page = try XCTUnwrap(EBookTextPageSnapshot(continuous: input))
                    let placement = EBookTextViewportSnapshot.Placement(page: page, origin: CGPoint(x: 8, y: y))
                    y += page.crop.height
                    return placement
                }
            }

            let native = try pages(speaking: 0)
            let before = try placements(native)
            let after = try placements(pages(speaking: 1))
            let silent = try placements(pages(speaking: nil))
            let seam = before[1].origin.y
            let viewport = CGRect(x: 3, y: seam - 80, width: 400, height: 156)
            let direction = acrossChapter ? "across chapters" : "within chapter"
            try await checkScrollStrips(before, viewport: viewport, alongX: false, label: direction)
            let initial = try EBookTextViewportSnapshot(placements: before, viewport: viewport)
            XCTAssertEqual(initial.fragments.count, 2)
            XCTAssertEqual(initial.fragments.map(\.placement.page.spineIndex), acrossChapter ? [0, 1] : [0, 0])
            XCTAssertEqual(initial.fragments.map(\.placement.page.pageIndex), [lowerPage, upperPage])
            XCTAssertNil(initial.locate(CGPoint(x: 2, y: 90)))
            XCTAssertThrowsError(try EBookTextViewportSnapshot(placements: Array(before.reversed()), viewport: viewport))
            for (fragment, original) in zip(initial.fragments, native) {
                let page = fragment.placement.page
                let chapter = original.layout.chapter
                XCTAssertEqual(chapter.logicalRange(for: try XCTUnwrap(page.selectionCFI)), original.selection)
                let offset = try XCTUnwrap(original.layout.continuousAnchorOffset(onPage: page.pageIndex,
                                                                                in: fragment.visiblePageRect.bookRect))
                let anchor = try XCTUnwrap(chapter.pointSelector(at: offset, affinity: .after))
                XCTAssertEqual(chapter.logicalPoint(for: anchor, affinity: .after), offset)
                let pageStart = try XCTUnwrap(original.layout.logicalRange(onPage: page.pageIndex)).lowerBound
                let restore = original.layout.continuousLeadingOffset(forLogicalOffset: offset,
                                                                      onPage: page.pageIndex, mode: .horizontal)
                if offset == pageStart {
                    XCTAssertNil(restore, "A page-start CFI restores to the start of the scroll row")
                } else {
                    let inset = try XCTUnwrap(restore)
                    let row = page.crop
                    XCTAssertGreaterThanOrEqual(inset, 0)
                    XCTAssertLessThan(inset, row.height)
                }
                let rect = try XCTUnwrap(fragment.selectionRects.first)
                let point = try XCTUnwrap(initial.locate(CGPoint(x: rect.midX, y: rect.midY)))
                XCTAssertEqual(point.page.pageIndex, page.pageIndex)
                XCTAssertEqual(point.page.spineIndex, page.spineIndex)
                let hit = try XCTUnwrap(original.layout.hit(at: point.pagePoint.bookPoint, onPage: page.pageIndex))
                XCTAssertTrue(try XCTUnwrap(original.selection).contains(hit.logicalOffset))
            }

            let advancedRect = viewport.offsetBy(dx: 0, dy: 80.5)
            let advanced = try EBookTextViewportSnapshot(placements: after, viewport: advancedRect, pixelsPerPoint: 2)
            XCTAssertEqual(advanced.fragments.count, 1)
            XCTAssertEqual(advanced.fragments[0].placement.page.pageStartCFI, initial.fragments[1].placement.page.pageStartCFI)
            XCTAssertEqual(advanced.fragments[0].placement.page.selectionCFI, initial.fragments[1].placement.page.selectionCFI)
            XCTAssertEqual(advanced.fragments[0].visiblePageRect.minY, 0.5, accuracy: 0.001)

            let defaultOutput = try await EBookTextViewportRenderer(system: { try system.render($0) }).render(initial)
            guard case .system = defaultOutput.path else { return XCTFail("Expected the default system renderer") }
            let initialBytes = try rgba(defaultOutput.output)
            let width = defaultOutput.output.width, height = defaultOutput.output.height
            let legacy = try rgba(width, height) { context in
                context.translateBy(x: -viewport.minX, y: CGFloat(height) + viewport.minY)
                context.scaleBy(x: 1, y: -1)
                for (input, placement) in zip(native, before) {
                    context.saveGState()
                    defer { context.restoreGState() }
                    context.translateBy(x: placement.origin.x, y: placement.origin.y)
                    context.clip(to: placement.page.crop)
                    system.draw(input, in: context)
                }
            }
            assertFixedPixels(legacy, initialBytes, label: "continuous \(direction) native")
            let row = before[0].page
            let rowImage = try system.render(row)
            let nativeRow = try rgba(rowImage.width, rowImage.height) { context in
                context.translateBy(x: 0, y: CGFloat(rowImage.height))
                context.scaleBy(x: 1, y: -1)
                try system.draw(row, in: context)
            }
            XCTAssertTrue(try rgba(rowImage) == nativeRow, "Native scroll row should preserve the rendered bitmap")

            let partial = try EBookTextViewportSnapshot(placements: before,
                                                        viewport: viewport.offsetBy(dx: 0.5, dy: 9.5), pixelsPerPoint: 2)
            let noSpeech = try EBookTextViewportSnapshot(placements: silent, viewport: viewport)
            let nextSpeech = try EBookTextViewportSnapshot(placements: after, viewport: viewport)
            let silentGPU = try await coordinator.render(noSpeech)
            guard case .mvg = silentGPU.path else { return XCTFail("Expected a complete Metal viewport") }
            let baseline = try rgba(system.render(noSpeech))
            let gpuBaseline = try rgba(silentGPU.output)
            for snapshot in [initial, nextSpeech, partial, advanced] {
                let result = try await coordinator.render(snapshot)
                guard case .mvg = result.path else { return XCTFail("Unexpected scroll viewport fallback") }
                let systemBytes = try rgba(system.render(snapshot)), metalBytes = try rgba(result.output)
                assertFixedPixels(systemBytes, metalBytes, label: "continuous \(direction) \(snapshot.pixelsPerPoint)×")
                if snapshot.crop == viewport {
                    let high = snapshot.fragments.flatMap { $0.highlightRects.flatMap { $0 } }
                    XCTAssertEqual(snapshot.fragments.filter { !$0.highlightRects.isEmpty }.count, 1)
                    for (rendered, unchanged) in [(systemBytes, baseline), (metalBytes, gpuBaseline)] {
                        let changed = stride(from: 0, to: rendered.count, by: 4).filter {
                            rendered[$0..<($0 + 4)] != unchanged[$0..<($0 + 4)]
                        }
                        XCTAssertFalse(changed.isEmpty)
                        XCTAssertTrue(changed.allSatisfy { offset in
                            let point = CGPoint(x: Double((offset / 4) % width) + 0.5,
                                                y: Double((offset / 4) / width) + 0.5)
                            return high.contains { $0.insetBy(dx: -1, dy: -1).contains(point) }
                        })
                    }
                }
            }

            if !acrossChapter {
                // Mounted rows far into a long chapter retain viewport-local device coordinates.
                let distance: CGFloat = 1_048_576
                let distantPages = before.map {
                    EBookTextViewportSnapshot.Placement(page: $0.page, origin: CGPoint(x: $0.origin.x, y: $0.origin.y + distance))
                }
                let distant = try EBookTextViewportSnapshot(placements: distantPages,
                                                            viewport: viewport.offsetBy(dx: 0, dy: distance))
                let nearbyGPU = try await coordinator.render(initial)
                let distantGPU = try await coordinator.render(distant)
                guard case .mvg = nearbyGPU.path, case .mvg = distantGPU.path
                else { return XCTFail("Expected the shifted viewport to use Metal") }
                XCTAssertTrue(try rgba(nearbyGPU.output) == rgba(distantGPU.output))
                XCTAssertTrue(try initialBytes == rgba(system.render(distant)))
            }
        }
    }

    @MainActor
    func testContinuousTextViewportFallsBackAsAWhole() async throws {
        let layouts = try scrollLayouts("cross-chapter-spread", paths: ["dusk.xhtml", "dawn.xhtml"])
        let first = try XCTUnwrap(layouts[0].pages.indices.last)
        let a = try XCTUnwrap(EBookTextPageSnapshot(continuous: EBookNativePage(layout: layouts[0], index: first)))
        let b = try XCTUnwrap(EBookTextPageSnapshot(continuous: EBookNativePage(layout: layouts[1], index: 0)))
        let placements: [EBookTextViewportSnapshot.Placement] = [
            .init(page: a, origin: .zero),
            .init(page: b, origin: CGPoint(x: 0, y: a.crop.height))
        ]
        let viewport = CGRect(x: 0, y: a.crop.height - 30, width: a.crop.width, height: 100)
        let snapshot = try EBookTextViewportSnapshot(placements: placements, viewport: viewport, pixelsPerPoint: 2)
        XCTAssertEqual(snapshot.fragments.count, 2)
        let system = SystemPageRenderer()
        let expected = try rgba(system.render(snapshot))
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let smallBudget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 1024, inFlight: 1)
        let limited = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device, budget: smallBudget))
        let fallback = try await EBookTextViewportRenderer(system: { try system.render($0) },
                                                         mvg: limited.render).render(snapshot)
        guard case .fallback(.budget) = fallback.path else { return XCTFail("Expected a real viewport budget failure") }
        XCTAssertEqual(try rgba(fallback.output), expected)
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let lateFailure = EBookTextViewportRenderer(system: { try system.render($0) }, mvg: { _ in
            _ = try await metal.render(a)
            throw EBookFallbackReason.missingResource
        })
        let recovered = try await lateFailure.render(snapshot)
        guard case .fallback(.missingResource) = recovered.path else { return XCTFail("Expected the whole viewport fallback") }
        XCTAssertEqual(try rgba(recovered.output), expected)
    }

    private func inlineArtworkLayout(pendingImage: Bool = false, direction: String? = nil, animated: String? = nil) throws -> EBookLayout {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "inline-artwork", withExtension: "epub",
                                                  subdirectory: "Fixtures"))
        let book = try FileLayoutBook(source: .archive(Archive(file: url)), paths: ["chapter.xhtml"])
        // Reuse the same four objects in both vertical flows, with ordinary CJK prose.
        let chapter = try book.chapter(at: 0) { bytes in
            if let animated {
                return Data(String(decoding: bytes, as: UTF8.self)
                    .replacingOccurrences(of: "flag.png", with: animated).utf8)
            }
            guard let direction else { return bytes }
            let source = String(decoding: bytes, as: UTF8.self)
                .replacingOccurrences(of: "<body>", with: "<body style=\"writing-mode: \(direction)\">")
                .replacingOccurrences(of: "The chart shows a ", with: "码头旁有")
                .replacingOccurrences(of: " beside the pier.\nCheck the ", with: "，请核对")
                .replacingOccurrences(of: " before crossing.", with: "再渡河。")
                .replacingOccurrences(of: "Start the calculation with ", with: "开始计算")
                .replacingOccurrences(of: " and read the result aloud.", with: "并读出结果。")
                .replacingOccurrences(of: "The printed legend uses ", with: "图例使用")
                .replacingOccurrences(of: " as a reference. The final note stays in place.", with: "作为参照。")
            return Data(source.utf8)
        }
        var appearance = LayoutAppearance()
        appearance.theme = .paper
        let viewport = CGSize(width: 500, height: direction == nil ? 250 : 480)
        let configuration = EBookLayout.Configuration(viewport: viewport.bookSize, appearance: appearance)
        var images = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        if pendingImage { images[.init(path: "flag.png")] = .pending }
        return try EBookLayout(package: book, chapter: chapter, configuration: configuration, imageDimensions: images)
    }

    // Synthetic 160 × 96 red/blue frames, 70/130 ms, infinite loop.
    private var timedImages: [(String, String)] {
        [
            ("gif", """
                R0lGODlhoABgAPAAAP8AAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQABwAAACwAAAAAoABgAAAClYSPqcvtD6OctNqLs968+w+G
                4kiW5omm6sq27gvH8kzX9o3n+s73/g8MCofEovGITCqXzKbzCY1Kp9Sq9YrNarfcrvcLDovH5LL5jE6r1+y2+w2Py+f0uv2Oz+v3
                /L7/DxgoOEhYaHiImKi4yNjo+AgZKTlJWWl5iZmpucnZ6fkJGio6SlpqeoqaqrrK2ur6Chsru1gAACH5BAANAAAALAAAAACgAGAA
                gAAA/wAAAAKVhI+py+0Po5y02ouz3rz7D4biSJbmiabqyrbuC8fyTNf2jef6zvf+DwwKh8Si8YhMKpfMpvMJjUqn1Kr1is1qt9yu
                9wsOi8fksvmMTqvX7Lb7DY/L5/S6/Y7P6/f8vv8PGCg4SFhoeIiYqLjI2Oj4CBkpOUlZaXmJmam5ydnp+QkaKjpKWmp6ipqqusra
                6voKGyu7WAAAOw==
                """),
            ("webp", """
                UklGRpAAAABXRUJQVlA4WAoAAAACAAAAnwAAXwAAQU5JTQYAAAAAAP//AABBTk1GLgAAAAAAAAAAAJ8AAF8AAEYAAAJWUDhMFgAA
                AC+fwBcABxD9j/6HAUgI//8rEf1P/QJBTk1GLgAAAAAAAAAAAJ8AAF8AAIIAAABWUDhMFgAAAC+fwBcABxDR//6HAUgI//8rEf1P
                /QI=
                """),
            ("png", """
                iVBORw0KGgoAAAANSUhEUgAAAKAAAABgCAYAAACaJ3mZAAAACGFjVEwAAAACAAAAAPONk3AAAAAaZmNUTAAAAAAAAACgAAAAYAAA
                AAAAAAAAAAcAZAAAB8STTQAAAMVJREFUeNrt0jENAAAIwLD5Nw0HInh61MCypga+JAIGxIBgQAwIBsSAYEAMCAbEgGBADAgGxIBg
                QAwIBsSAYEAMCAbEgGBADAgGxIBgQAwIBsSAYEAMiAGFwIAYEAyIAcGAGBAMiAHBgBgQDIgBwYAYEAyIAcGAGBAMiAHBgBgQDIgB
                wYAYEAyIAcGAGBAMiAExIBgQA4IBMSAYEAOCATEgGBADggExIBgQA4IBMSAYEAOCATEgGBADggExIBgQA4IBMSCcBWYsjvowBJXI
                AAAAGmZjVEwAAAABAAAAoAAAAGAAAAAAAAAAAAANAGQAANYHYTgAAADIZmRBVAAAAAJ42u3SMQ0AAAzDsPIn3UklsceHCURJ0sIf
                ETAgBgQDYkAwIAYEA2JAMCAGBANiQDAgBgQDYkAwIAYEA2JAMCAGBANiQDAgBgQDYkAwIAYEA2JADAgGxIBgQAwIBsSAYEAMCAbE
                gGBADAgGxIBgQAwIBsSAYEAMCAbEgGBADAgGxIBgQAwIBsSAYEAMiAHBgBgQDIgBwYAYEAyIAcGAGBAMiAHBgBgQDIgBwYAYEAyI
                AcGAGBAMiAHBgBgQDIgBYQ7XJI76NvjtMwAAAABJRU5ErkJggg==
                """),
        ]
    }

    // Full-canvas red/blue frames. Build containers outside the timed section.
    private func largeAnimations() throws -> [(String, Data)] {
        func be(_ n: Int) -> Data {
            withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) }
        }
        func le(_ n: Int) -> Data { Data(be(n).reversed()) }
        func chunk(_ tag: String, _ payload: Data) -> Data {
            let body = Data(tag.utf8) + payload
            let crc = body.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(body.count)) }
            return be(payload.count) + body + be(Int(crc))
        }
        // GIF LZW: emit constant runs of length 1,2,...,250, then clear
        // before widening the nine-bit dictionary.
        var codes = Data()
        var bits = 0, pending = 0
        func emit(_ code: Int) {
            bits |= code << pending
            pending += 9
            while pending >= 8 {
                codes.append(UInt8(truncatingIfNeeded: bits))
                bits >>= 8
                pending -= 8
            }
        }
        var remaining = 1024 * 768
        while remaining > 0 {
            emit(256)
            for length in 1...250 where remaining > 0 {
                let run = min(remaining, length)
                emit(run == 1 ? 0 : 256 + run)
                remaining -= run
            }
        }
        emit(257)
        if pending > 0 { codes.append(UInt8(bits)) }
        var blocks = Data([8])
        for offset in stride(from: 0, to: codes.count, by: 255) {
            let part = codes[offset...].prefix(255)
            blocks.append(UInt8(part.count))
            blocks.append(part)
        }
        blocks.append(0)
        var gif = Data("GIF89a".utf8) + Data([0,4,0,3,0,0,0])
        gif += Data([33,255,11]) + Data("NETSCAPE2.0".utf8) + Data([3,1,0,0,0])
        var web = Data("WEBPVP8X".utf8) + le(10) + Data([2,0,0,0,255,3,0,255,2,0])
        web += Data("ANIM".utf8) + le(6) + Data(count: 6)
        // Two lossless VP8L chunks for the same solid colors.
        let vp8 = try [
            "UklGRkQAAABXRUJQVlA4TDcAAAAv/8O/AAcQ/Y/+BwQCyf7kGxTR/4z//Oc///nPf/7zn//85z//+c9//vOf//znP//5z3/+838DAA==",
            "UklGRkQAAABXRUJQVlA4TDcAAAAv/8O/AAcQ0f/+BwQCyf7kGxTR/4z//Oc///nPf/7zn//85z//+c9//vOf//znP//5z3/+838DAA=="
        ].map { try XCTUnwrap(Data(base64Encoded: $0)).dropFirst(12) }
        let dimensions = be(1024) + be(768)
        var png = Data([137,80,78,71,13,10,26,10]) + chunk("IHDR", dimensions + Data([8,2,0,0,0]))
        png += chunk("acTL", be(120) + be(0))
        let colors = [Data([255,0,0]), Data([0,0,255])]
        let compressed = try colors.map { color -> Data in
            var line = Data([0]), raw = Data()
            for _ in 0..<1024 { line += color }
            for _ in 0..<768 { raw += line }
            var size = compressBound(uLong(raw.count))
            var out = [UInt8](repeating: 0, count: Int(size))
            let status = raw.withUnsafeBytes {
                compress(&out, &size, $0.bindMemory(to: UInt8.self).baseAddress, uLong(raw.count))
            }
            guard status == Z_OK else { throw EBookError.invalidConfiguration }
            return Data(out.prefix(Int(size)))
        }
        for i in 0..<120 {
            let k = i % 2
            gif += Data([33,249,4,0,7,0,0,0,44,0,0,0,0,0,4,0,3,128])
            gif += colors[k] + Data(count: 3) + blocks
            let header = Data(count: 6) + Data([255,3,0,255,2,0,70,0,0,2])
            web += Data("ANMF".utf8) + le(16 + vp8[k].count) + header + vp8[k]
            let control = be(max(0, i * 2 - 1)) + dimensions + Data(count: 8) + Data([0,7,0,100,0,0])
            png += chunk("fcTL", control)
            png += i == 0 ? chunk("IDAT", compressed[k]) : chunk("fdAT", be(i * 2) + compressed[k])
        }
        gif.append(59)
        png += chunk("IEND", Data())
        return [("gif", gif), ("webp", Data("RIFF".utf8) + le(web.count) + web), ("png", png)]
    }

    @MainActor
    private func animationPage(_ format: String, data: Data, directory: URL) throws -> EBookNativePage {
        let markup = """
            <html xmlns="http://www.w3.org/1999/xhtml"><body>
            <p>Signal flags</p><p><img src="flag.\(format)" width="512" height="384" alt="flag"/></p>
            <p>Read the next signal.</p></body></html>
            """
        try Data(markup.utf8).write(to: directory.appendingPathComponent("chapter.xhtml"))
        try data.write(to: directory.appendingPathComponent("flag.\(format)"))
        let book = FileLayoutBook(source: .directory(directory), paths: ["chapter.xhtml"])
        let chapter = try book.chapter(at: 0)
        let images = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        let config = EBookLayout.Configuration(viewport: CGSize(width: 1032, height: 1376).bookSize,
                                                appearance: LayoutAppearance())
        let layout = try EBookLayout(package: book, chapter: chapter, configuration: config, imageDimensions: images)
        return EBookNativePage(layout: layout, index: 0)
    }

    @MainActor
    func testAnimatedSimultaneousPlayback() async throws {
        try await checkSixImages(centered: false)
        try await checkSixImages(centered: true)
        try await checkSixImages(centered: true, footer: true)
    }

    @MainActor
    private func checkSixImages(centered: Bool, footer: Bool = false) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var body = ""
        for i in 0..<6 {
            let (format, encoded) = timedImages[i % 3]
            let path = "signal-\(i).\(format)"
            let data = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
            try data.write(to: directory.appendingPathComponent(path))
            body += "<p><img src=\"\(path)\" width=\"160\" height=\"96\" alt=\"Signal \(i)\"/></p>"
        }
        // Force rejection after earlier bands have already passed validation.
        if footer { body += "<p style='text-align:left'>Keep this margin</p>" }
        let style = centered ? "<head><style>p {text-align:center}</style></head>" : ""
        let markup = "<html xmlns=\"http://www.w3.org/1999/xhtml\">\(style)<body>\(body)</body></html>"
        try Data(markup.utf8).write(to: directory.appendingPathComponent("chapter.xhtml"))
        let book = FileLayoutBook(source: .directory(directory), paths: ["chapter.xhtml"])
        let chapter = try book.chapter(at: 0)
        let images = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        let config = EBookLayout.Configuration(viewport: CGSize(width: 1032, height: 1376).bookSize,
                                                appearance: LayoutAppearance(columns: .single))
        let layout = try EBookLayout(package: book, chapter: chapter, configuration: config, imageDimensions: images)
        let input = EBookNativePage(layout: layout, index: 0)
        let player = EBookImagePlayback()
        func capture() throws -> EBookTextPageSnapshot {
            try player.capture { try XCTUnwrap(EBookTextPageSnapshot(input)) }
        }
        let metal = try EBookMetalPageRenderer.makeDefault()
        let window = EBookMetalSurface(renderer: metal)
        defer { window.releaseResources() }
        let large = try player.capture { try XCTUnwrap(EBookTextPageSnapshot(input, pixelsPerPoint: 2)) }
        func verifyStorage(_ frame: EBookMetalFrame) throws {
            guard frame.isShared else {
                #if os(iOS) && !targetEnvironment(simulator)
                XCTFail("Expected a shared Metal texture on the test iPad")
                #endif
                return
            }
            let texture = try XCTUnwrap(frame.texture)
            let buffer = try XCTUnwrap(texture.buffer)
            let presentation = try frame.presentationBytes()
            XCTAssertEqual(presentation.data.bytes, UnsafeRawPointer(buffer.contents()))
            XCTAssertEqual(presentation.stride, texture.bufferBytesPerRow)
        }
        let bandFrame = try await window.displayFrame(.page(large))
        try verifyStorage(bandFrame)
        let banded = try bandFrame.systemImage()
        let full = try await metal.render(large)
        XCTAssertTrue(try rgba(banded) == rgba(full), "Banded poster must match a single Metal render")
        let streamed = try await window.displayFrame(.page(large), compactingFor: player)
        try verifyStorage(streamed)
        if footer || !centered || !bandFrame.isShared {
            XCTAssertEqual(streamed.posterInset, 0)
            XCTAssertTrue(try rgba(streamed.systemImage()) == rgba(full))
            if footer { return }
        }
        let largePlan = try window.animation(.page(large), player: player)
        let compact = try await largePlan.compactPoster(bandFrame)
        if centered, bandFrame.isShared {
            let result = try XCTUnwrap(compact)
            let center = try result.image.systemImage()
            XCTAssertEqual(streamed.posterInset, result.inset)
            XCTAssertTrue(try rgba(streamed.systemImage()) == rgba(center))
            XCTAssertEqual(center.width + 2 * result.inset, full.width)
            XCTAssertEqual(center.height, full.height)
            let rebuilt = try rgba(full.width, full.height) { context in
                context.interpolationQuality = .none
                let edge = CGRect(x: 0, y: 0, width: 1, height: center.height)
                let left = try XCTUnwrap(center.cropping(to: edge))
                let right = try XCTUnwrap(center.cropping(to: edge.offsetBy(dx: CGFloat(center.width - 1), dy: 0)))
                let side = CGRect(x: 0, y: 0, width: result.inset, height: center.height)
                context.draw(left, in: side)
                context.draw(right, in: side.offsetBy(dx: CGFloat(full.width - result.inset), dy: 0))
                context.draw(center, in: CGRect(x: result.inset, y: 0, width: center.width, height: center.height))
            }
            XCTAssertTrue(rebuilt == (try rgba(full)))
        } else {
            XCTAssertNil(compact)
        }
        let first = try capture()
        let poster = try await window.display(.page(first))
        XCTAssertEqual(window.cachedBytes, 0, "Animated posters should not occupy the neighbor cache")
        let plan = try window.animation(.page(first), player: player)
        let animated = try XCTUnwrap(plan.pixelBounds)
        XCTAssertLessThan(animated.width, Double(poster.width) / 2)
        for index in 1...2 {
            let advanced = try await player.advance()
            XCTAssertTrue(advanced)
            let tiles = try await plan.draw()
            XCTAssertEqual(tiles.count, 6)
            for tile in tiles {
                try verifyStorage(tile.image)
                XCTAssertGreaterThanOrEqual(Double(tile.x), animated.minX)
                XCTAssertGreaterThanOrEqual(Double(tile.y), animated.minY)
                XCTAssertLessThanOrEqual(Double(tile.x + tile.image.width), animated.maxX)
                XCTAssertLessThanOrEqual(Double(tile.y + tile.image.height), animated.maxY)
            }
            let merged = try rgba(poster.width, poster.height) { context in
                context.draw(poster, in: CGRect(x: 0, y: 0, width: poster.width, height: poster.height))
                for tile in tiles {
                    let image = try tile.image.systemImage()
                    context.draw(image, in: CGRect(x: tile.x, y: poster.height - tile.y - image.height,
                                                   width: image.width, height: image.height))
                }
            }
            let snapshot = try capture()
            let full = try await metal.render(snapshot)
            XCTAssertTrue(merged == (try rgba(full)))
            XCTAssertTrue((merged == (try rgba(poster))) == (index == 2))
            assertFixedPixels(try rgba(SystemPageRenderer().render(snapshot)), merged,
                              label: "simultaneous animation \(index)")
        }
    }

    @MainActor
    func testAnimatedPageHandoff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (format, data) in try largeAnimations() {
            // Cancel near the start of a full-canvas decode. Whether the
            // task consumed frame zero or not, no pixels may go missing.
            let cursor = try XCTUnwrap(ImageAnimationDecoder(data, maxSize: 1024))
            let started = AsyncStream<Void>.makeStream()
            let decoding = Task.detached {
                started.continuation.yield(())
                return cursor.next()
            }
            for await _ in started.stream { break }
            try await Task.sleep(for: .microseconds(200))
            decoding.cancel()
            let delivered = await decoding.value
            let red = try XCTUnwrap((delivered ?? cursor.next())?.pixels)
            XCTAssertEqual(red.bytes.first, 255)
            XCTAssertEqual(cursor.next()?.pixels?.bytes.first, 0)

            let input = try animationPage(format, data: data, directory: directory)
            var player = EBookImagePlayback()
            func frame(_ source: EBookImagePlayback) throws -> [UInt8] {
                let page = try source.capture { try XCTUnwrap(EBookTextPageSnapshot(input)) }
                return try rgba(SystemPageRenderer().render(page))
            }
            let poster = try frame(player)
            for index in 1...5 {
                let destination = player.nextPage()
                let shown = try frame(player)
                let due = try await player.prepareNext()
                XCTAssertNotNil(due)
                XCTAssertTrue(try frame(destination) == shown)
                let inherited = try await destination.prepareNext()
                XCTAssertEqual(inherited, due, "Lost deadline at frame \(index)")
                let next = try frame(destination)
                XCTAssertTrue(try frame(player) == next)
                XCTAssertEqual(next == poster, index.isMultiple(of: 2))
                // A turn may also use the frame prepared before its deadline.
                // The destination starts at that generation without consuming
                // the next decoder step until its own first update.
                let promoted = destination.nextPage()
                XCTAssertTrue(try frame(promoted) == next)
                player = promoted
            }
        }
    }

    @MainActor
    func timedAdvance(_ player: EBookImagePlayback, label: String, index: Int) async throws {
        let called = ContinuousClock.now
        let step = try await player.advance(preparing: false)
        let returned = ContinuousClock.now
        let t = try XCTUnwrap(step)
        func ms(_ duration: Duration) -> Double { duration / .milliseconds(1) }
        print("Pacing \(label) frame=\(index) dispatch=\(ms(t.start - called)) decode=\(ms(t.decoded - t.start)) wait=\(ms(t.resumed - t.decoded)) late=\(ms(t.resumed - t.deadline)) actor=\(ms(returned - t.resumed))")
    }

    @MainActor
    func testAnimatedLargePlayback() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let metal = try EBookMetalPageRenderer.makeDefault()
        let window = EBookMetalSurface(renderer: metal)
        defer { window.releaseResources() }
        let system = SystemPageRenderer()
        for (format, data) in try largeAnimations() {
            let input = try animationPage(format, data: data, directory: directory)
            let player = EBookImagePlayback()
            func snapshot() throws -> EBookTextPageSnapshot {
                try player.capture { try XCTUnwrap(EBookTextPageSnapshot(input, pixelsPerPoint: 2)) }
            }
            let first = try snapshot()
            XCTAssertTrue(player.hasAnimations)
            let poster = try await window.display(.page(first))
            let animation = try window.animation(.page(first), player: player)
            var firstTile: EBookMetalFrame?
            for index in 1...4 {
                let advanced = try await player.advance()
                XCTAssertTrue(advanced)
                let frame = try snapshot()
                let start = CACurrentMediaTime()
                let patches = try await animation.draw()
                let patch = try XCTUnwrap(patches.first)
                let image = try patch.image.systemImage()
                let endPatch = CACurrentMediaTime()
                if index == 1 { firstTile = patch.image }
                if index == 2 { XCTAssertFalse(firstTile === patch.image) }
                if index == 3, firstTile?.isShared == true { XCTAssertTrue(firstTile === patch.image) }
                let full = try await metal.render(frame)
                let endFull = CACurrentMediaTime()
                let native = try system.render(frame)
                let endSystem = CACurrentMediaTime()
                print("Large draw \(format) frame=\(index) area=\(image.width * image.height) patch=\((endPatch - start) * 1000) full=\((endFull - endPatch) * 1000) system=\((endSystem - endFull) * 1000)")
                XCTAssertEqual(patches.count, 1)
                XCTAssertLessThan(image.width * image.height, full.width * full.height)
                let merged = try rgba(full.width, full.height) { context in
                    context.draw(poster, in: CGRect(x: 0, y: 0, width: full.width, height: full.height))
                    context.draw(image, in: CGRect(x: patch.x, y: full.height - patch.y - image.height,
                                                   width: image.width, height: image.height))
                }
                XCTAssertTrue(merged == (try rgba(full)), "Large patch mismatch \(format) \(index)")
                XCTAssertTrue((try rgba(poster) == merged) == index.isMultiple(of: 2))
                assertFixedPixels(try rgba(native), merged, label: "large animated \(format) \(index)")
            }
            // A separate uninterrupted pass keeps full-page pixel comparisons
            // out of the playback clock. Include the return to the poster.
            let live = EBookImagePlayback()
            let page = try live.capture { try XCTUnwrap(EBookTextPageSnapshot(input, pixelsPerPoint: 2)) }
            _ = try await window.display(.page(page))
            let plan = try window.animation(.page(page), player: live)
            let began = CACurrentMediaTime()
            var previous = began
            var intervals = [Double]()
            for index in 1...120 {
                try await timedAdvance(live, label: "live " + format, index: index)
                let start = CACurrentMediaTime()
                let trace = MVGFrameTrace()
                let updates = try await MVGFrameTrace.$current.withValue(trace) { try await plan.draw() }
                let tile = try XCTUnwrap(updates.first)
                let bitmap = try tile.image.systemImage()
                let shown = CACurrentMediaTime()
                if shown - start > 0.025 {
                    print("Slow tile \(format) frame=\(index) trace=\(trace.milliseconds)")
                }
                intervals.append((shown - previous) * 1000)
                previous = shown
                let reference = try live.capture { try XCTUnwrap(EBookTextPageSnapshot(input, pixelsPerPoint: 2)) }
                let beforeSystem = CACurrentMediaTime()
                let native = try system.render(reference)
                let end = CACurrentMediaTime()
                // Check a single interior pixel on both paths at every deadline.
                let x = bitmap.width / 2, y = bitmap.height / 2
                let sample = try XCTUnwrap(bitmap.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
                let other = try XCTUnwrap(native.cropping(to: CGRect(x: tile.x + x, y: tile.y + y, width: 1, height: 1)))
                let expected: [UInt8] = index.isMultiple(of: 2) ? [255, 0, 0, 255] : [0, 0, 255, 255]
                XCTAssertEqual(try rgba(sample), expected)
                XCTAssertEqual(try rgba(other), expected)
                print("Live draw \(format) frame=\(index) tile=\((shown - start) * 1000) system=\((end - beforeSystem) * 1000)")
            }
            intervals.sort()
            print("Live pass \(format) seconds=\(previous - began) p95=\(intervals[113]) max=\(intervals[119]) missed=\(intervals.filter { $0 >= 140 }.count)")
        }
    }

    func testAnimatedLargeSequence() throws {
        for (format, data) in try largeAnimations() {
            let start = CACurrentMediaTime()
            let decoder = try XCTUnwrap(ImageAnimationDecoder(data, maxSize: 1024))
            let setup = (CACurrentMediaTime() - start) * 1000
            for index in 0..<120 {
                let before = CACurrentMediaTime()
                let result = decoder.next()
                let ms = (CACurrentMediaTime() - before) * 1000
                let frame = try XCTUnwrap(result)
                XCTAssertEqual(frame.frameCount, 120)
                XCTAssertEqual(frame.durationMilliseconds, 70)
                let pixels = try XCTUnwrap(frame.pixels)
                let expected: [UInt8] = index.isMultiple(of: 2) ? [255, 0, 0, 255] : [0, 0, 255, 255]
                XCTAssertEqual(Array(pixels.bytes.prefix(4)), expected)
                XCTAssertEqual(Array(pixels.bytes.suffix(4)), expected)
                print("Stream decode \(format) frame=\(index) ms=\(ms) setup=\(setup)")
            }
            XCTAssertNil(decoder.next())
            for index in [0, 60, 119] {
                let start = CACurrentMediaTime()
                let decoded = ImageDecoder.decode(data, maxSize: 1024, frameIndex: index)
                let elapsed = (CACurrentMediaTime() - start) * 1000
                let frame = try XCTUnwrap(decoded, "\(format) \(index)")
                XCTAssertEqual(frame.frameCount, 120)
                XCTAssertEqual(frame.durationMilliseconds, 70)
                let pixels = try XCTUnwrap(frame.pixels)
                XCTAssertEqual(pixels.bytes.count, 1024 * 768 * 4)
                let color: [UInt8] = index % 2 == 0 ? [255,0,0,255] : [0,0,255,255]
                XCTAssertEqual(Array(pixels.bytes.prefix(4)), color)
                XCTAssertEqual(Array(pixels.bytes.suffix(4)), color)
                print("Animation large \(format) frame=\(index) ms=\(elapsed)")
            }
        }
    }

    func testAnimationDecodeProfile() throws {
        for (format, encoded) in timedImages {
            let data = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
            for index in 0...1 {
                var samples = [Double]()
                for step in 0...30 {
                    let start = CACurrentMediaTime()
                    let result = ImageDecoder.decode(data, maxSize: 160, frameIndex: index)
                    let elapsed = (CACurrentMediaTime() - start) * 1000
                    let frame = try XCTUnwrap(result)
                    XCTAssertEqual(frame.frameCount, 2)
                    XCTAssertEqual(frame.animationPlays, 0)
                    XCTAssertEqual(frame.durationMilliseconds, index == 0 ? 70 : 130)
                    XCTAssertEqual(frame.pixels?.bytes.count, 160 * 96 * 4)
                    if step > 0 { samples.append(elapsed) }
                }
                samples.sort()
                print("Animation decode \(format) frame=\(index) medianMS=\((samples[14] + samples[15]) / 2)")
            }
        }
    }

    @MainActor
    func testAnimatedFinitePlaybackAndCancellation() async throws {
        let due = ContinuousClock.now
        let delay = Duration.milliseconds(70)
        for late in [0, 5, 69, 70, 144] {
            let resumed = due + .milliseconds(late)
            let next = EBookImagePlayback.nextDeadline(due: due, delay: delay, committed: resumed)
            XCTAssertEqual(next, (late >= 70 ? resumed : due) + delay)
        }
        var gif = try XCTUnwrap(Data(base64Encoded: timedImages[0].1, options: .ignoreUnknownCharacters))
        let marker = try XCTUnwrap(gif.range(of: Data("NETSCAPE2.0".utf8)))
        gif[marker.upperBound + 2] = 1 // one repeat after the first presentation
        XCTAssertEqual(ImageDecoder.decode(gif)?.animationPlays, 2)
        let layout = try inlineArtworkLayout(animated: "data:image/gif;base64," + gif.base64EncodedString())
        let page = EBookNativePage(layout: layout, index: 0)
        let system = SystemPageRenderer()
        let player = EBookImagePlayback()
        func draw() throws -> [UInt8] {
            try player.capture {
                try rgba(500, 250) { context in
                    context.translateBy(x: 0, y: 250)
                    context.scaleBy(x: 1, y: -1)
                    system.draw(page, in: context)
                }
            }
        }
        let first = try draw()
        XCTAssertTrue(player.hasAnimations)
        let cancelled = Task { try await player.advance() }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled viewport advanced")
        } catch is CancellationError {}
        XCTAssertTrue(try draw() == first)
        for i in 1...3 {
            let changed = try await player.advance()
            XCTAssertTrue(changed)
            XCTAssertEqual(try draw() == first, i == 2)
        }
        let ended = try await player.advance()
        XCTAssertFalse(ended)
        XCTAssertTrue(try draw() != first)
    }

    @MainActor
    func testAnimatedInlinePlayback() async throws {
        let metal = try EBookMetalPageRenderer.makeDefault()
        let window = EBookMetalSurface(renderer: metal)
        defer { window.releaseResources() }
        let system = SystemPageRenderer()
        for (format, encoded) in timedImages {
            let data = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
            let uri = "data:image/\(format);base64," + data.base64EncodedString()
            let layout = try inlineArtworkLayout(animated: uri)
            let input = EBookNativePage(layout: layout, index: 0)
            let player = EBookImagePlayback()
            func snapshot() throws -> EBookTextPageSnapshot {
                try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: input))
            }
            let first = try player.capture { try snapshot() }
            XCTAssertTrue(player.hasAnimations)
            let poster = try rgba(system.render(first))
            let gpuPoster = try await window.display(.page(first))
            let animation = try window.animation(.page(first), player: player)
            func checkPatch(_ reference: CGImage, index: Int) async throws {
                for step in 0...10 {
                    let start = CACurrentMediaTime()
                    let patches = try await animation.draw()
                    let patch = try XCTUnwrap(patches.first)
                    let image = try patch.image.systemImage()
                    let elapsed = (CACurrentMediaTime() - start) * 1000
                    XCTAssertEqual(patches.count, 1)
                    XCTAssertLessThan(image.width * image.height, reference.width * reference.height / 4)
                    if step == 0 {
                        let merged = try rgba(reference.width, reference.height) { context in
                            context.draw(gpuPoster, in: CGRect(x: 0, y: 0, width: reference.width, height: reference.height))
                            context.draw(image, in: CGRect(x: patch.x, y: reference.height - patch.y - image.height,
                                                          width: image.width, height: image.height))
                        }
                        XCTAssertTrue(merged == (try rgba(reference)), "Patch mismatch \(format) frame \(index)")
                    } else {
                        print("Animation draw \(format) Patch frame=\(index) ms=\(elapsed) area=\(image.width * image.height)")
                    }
                }
            }
            guard case .mvg = window.path else { return XCTFail("Expected Metal frame") }
            assertFixedPixels(poster, try rgba(gpuPoster), label: "animated \(format) first")
            let advanced = try await player.advance()
            XCTAssertTrue(advanced)
            let second = try player.capture { try snapshot() }
            let changed = try rgba(system.render(second))
            XCTAssertTrue(changed != poster)
            let gpuNext = try await window.display(.page(second))
            guard case .mvg = window.path else { return XCTFail("Expected Metal frame") }
            XCTAssertTrue(try rgba(gpuPoster) != rgba(gpuNext))
            try await checkPatch(gpuNext, index: 1)
            assertFixedPixels(changed, try rgba(gpuNext), label: "animated \(format) next")
            XCTAssertTrue(try rgba(system.render(snapshot())) == poster)
            let looped = try await player.advance()
            XCTAssertTrue(looped)
            try await checkPatch(gpuPoster, index: 0)
            let loop = try player.capture { try snapshot() }
            XCTAssertTrue(try rgba(system.render(loop)) == poster)

            // Alternate decoded snapshots without the page-window cache or playback timers.
            // Warm both frames before measuring and vary which renderer runs first.
            for step in 0..<22 {
                let frame = step.isMultiple(of: 2) ? first : second
                let order = (step / 2).isMultiple(of: 2) ? ["Metal", "System"] : ["System", "Metal"]
                for backend in order {
                    let start = CACurrentMediaTime()
                    let image: CGImage
                    if backend == "Metal" {
                        image = try await metal.render(frame)
                    } else {
                        image = try system.render(frame)
                    }
                    let elapsed = (CACurrentMediaTime() - start) * 1000
                    XCTAssertEqual(image.width, gpuPoster.width)
                    XCTAssertEqual(image.height, gpuPoster.height)
                    if step >= 2 {
                        print("Animation draw \(format) \(backend) frame=\(step % 2) ms=\(elapsed)")
                    }
                }
            }
        }
    }

    @MainActor
    func testInlineArtworkSharedPageSnapshots() async throws {
        try await checkInlineArtwork(direction: nil)
    }

    @MainActor
    func testVerticalInlineArtworkSnapshots() async throws {
        for direction in ["vertical-rl", "vertical-lr"] {
            try await checkInlineArtwork(direction: direction)
            try await checkInlineFallback(direction: direction)
        }
    }

    @MainActor
    private func checkInlineArtwork(direction: String?) async throws {
        let layout = try inlineArtworkLayout(direction: direction)
        XCTAssertEqual(layout.pages.count, 1)
        let chapter = layout.chapter
        let size = layout.pages[0].size
        let bounds = CGRect(origin: .zero, size: size.platformSize)
        let blocks = layout.accessibilityBlocks(onPage: 0, in: bounds.bookRect)
        let flag = try XCTUnwrap(blocks.first { $0.isImage && $0.label == "Signal flag" })
        let dial = try XCTUnwrap(blocks.first { $0.isImage && $0.label == "Tide dial" })
        let formula = try XCTUnwrap(blocks.first { $0.formula != nil && $0.label == "Root fraction" })
        let fallbackImage = try XCTUnwrap(blocks.first { $0.formula != nil && $0.label == "Printed symbol" })
        if let direction {
            XCTAssertEqual(layout.writingMode, direction == "vertical-rl" ? .verticalRightToLeft : .verticalLeftToRight)
            XCTAssertEqual(flag.frame.midX > fallbackImage.frame.midX, direction == "vertical-rl")
            XCTAssertLessThan(flag.frame.midY, dial.frame.midY)
        }
        for (image, filename) in [(flag, "flag.png"), (dial, "dial.svg")] {
            let point = CGPoint(x: image.frame.midX, y: image.frame.midY)
            XCTAssertEqual(layout.imagePreview(at: point.bookPoint, onPage: 0)?.reference.path, filename)
        }
        let detailRenderer = try EBookMetalPageRenderer.makeDefault()
        for item in [formula, fallbackImage] {
            let point = CGPoint(x: item.frame.midX, y: item.frame.midY)
            let hit = try XCTUnwrap(layout.formula(at: point.bookPoint, onPage: 0))
            let detail = try EBookDetailSnapshot(layout: layout, formula: hit, pixelsPerPoint: 2)
            let frame = try await detailRenderer.frame(detail)
            XCTAssertEqual(frame.width, Int(ceil(hit.size.width * 2)))
            let bytes = try frame.bgraBytes() as Data
            XCTAssertTrue(bytes.contains { $0 < 180 }, "Empty formula detail")
            XCTAssertEqual(hit.formula.range, item.source)
        }

        let text = chapter.text.string as NSString
        let before = try XCTUnwrap(Range(text.range(of: direction == nil ? "calculation" : "计算")))
        let after = try XCTUnwrap(Range(text.range(of: direction == nil ? "read the result" : "读出结果")))
        let selection = before.lowerBound..<after.upperBound
        let highlight = EBookLayout.Highlight(markID: nil, range: formula.source, color: .blue)
        let marked = EBookNativePage(layout: layout, index: 0, selection: selection, highlights: [highlight])
        let silent = EBookNativePage(layout: layout, index: 0, selection: selection)
        let full = try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: marked))
        let cropped = try XCTUnwrap(EBookTextPageSnapshot(marked, crop: bounds.insetBy(dx: 8, dy: 8), pixelsPerPoint: 2))
        let noSpeech = try XCTUnwrap(EBookTextPageSnapshot(silent))
        let selectionCFI = try XCTUnwrap(full.selectionCFI)
        XCTAssertEqual(chapter.logicalRange(for: selectionCFI), selection)
        XCTAssertEqual(cropped.selectionCFI, selectionCFI)
        XCTAssertEqual(full.selectionRects, layout.selectionRects(for: selection, onPage: 0).map(\.platformRect))
        XCTAssertTrue(full.selectionRects.contains { $0.intersects(formula.frame.platformRect) })
        XCTAssertEqual(full.highlightRects.flatMap { $0 }, layout.selectionRects(for: formula.source, onPage: 0).map(\.platformRect))
        XCTAssertEqual(chapter.logicalPoint(for: try XCTUnwrap(full.pageStartCFI), affinity: .after),
                       layout.logicalRange(onPage: 0)?.lowerBound)

        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let coordinator = EBookTextPageRenderer(system: { try system.render($0) }, mvg: metal.render)
        let normal = try await EBookTextPageRenderer(system: { try system.render($0) }).render(full)
        guard case .system = normal.path else { return XCTFail("System should remain the default") }
        let width = normal.output.width, height = normal.output.height
        let native = try rgba(width, height) { context in
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            system.draw(marked, in: context)
        }
        let base = try rgba(normal.output)
        assertFixedPixels(native, base, label: "\(direction ?? "horizontal") inline artwork native")
        let paintedPage = try rgba(width, height) { context in
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            try system.draw(full, in: context)
        }
        XCTAssertTrue(base == paintedPage, "Native backing receives the completed snapshot")

        if let direction {
            // Check the formula regions independently so blank paper cannot hide rotation errors.
            for object in [formula, fallbackImage] {
                let detail = try XCTUnwrap(EBookTextPageSnapshot(marked, crop: object.frame.integral.platformRect, pixelsPerPoint: 2))
                let output = try await coordinator.render(detail)
                guard case .mvg = output.path else { return XCTFail("Unexpected formula fallback") }
                assertFixedPixels(try rgba(system.render(detail)), try rgba(output.output),
                                  label: "\(direction) \(object.label) detail 2×")
            }
        }
        let quietGPU = try await coordinator.render(noSpeech)
        guard case .mvg = quietGPU.path else { return XCTFail("Unexpected inline page fallback") }
        let systemBaseline = try rgba(system.render(noSpeech)), metalBaseline = try rgba(quietGPU.output)
        let captured = metal.statistics
        XCTAssertGreaterThan(captured.bytes, 0)
        for snapshot in [full, cropped] {
            let trace = MVGFrameTrace()
            let output = try await MVGFrameTrace.$current.withValue(trace) {
                try await coordinator.render(snapshot)
            }
            guard case .mvg = output.path else { return XCTFail("Unexpected inline object fallback") }
            XCTAssertEqual(trace.directGlyphBatches, 0)
            if snapshot.crop == full.crop {
                XCTAssertGreaterThan(metal.statistics.hits, captured.hits)
                XCTAssertEqual(metal.statistics.misses, captured.misses)
                XCTAssertEqual(metal.statistics.bytes, captured.bytes)
                XCTAssertGreaterThan(trace.reuseCounters.plans, 0)
                XCTAssertGreaterThan(trace.reuseCounters.groups, 0)
                XCTAssertGreaterThan(trace.instanceCounters.buffered, 0)
            } else {
                // A different scale can move snapped HB baselines. Check
                // reuse at the new scale and compare with a fresh renderer.
                let before = metal.statistics
                let repeatImage = try await metal.render(snapshot)
                XCTAssertGreaterThan(metal.statistics.hits, before.hits)
                XCTAssertEqual(metal.statistics.misses, before.misses)
                XCTAssertEqual(metal.statistics.bytes, before.bytes)
                let fresh = try await EBookMetalPageRenderer.makeDefault().render(snapshot)
                let expected = try rgba(fresh)
                XCTAssertTrue(try rgba(output.output) == expected)
                XCTAssertTrue(try rgba(repeatImage) == expected)
            }
            let metalBytes = try rgba(output.output)
            assertFixedPixels(try rgba(system.render(snapshot)), metalBytes,
                              label: "\(direction ?? "horizontal") inline artwork \(snapshot.pixelsPerPoint)× system/Metal")
            guard snapshot.crop == full.crop else { continue }
            let objectInk: [(EBookLayout.AccessibilityBlock, (UInt8, UInt8, UInt8) -> Bool)] = [
                (flag, { r, g, b in Int(r) > Int(g) + 65 && Int(r) > Int(b) + 65 }),
                (dial, { r, g, b in Int(g) > Int(r) + 60 && Int(g) > Int(b) + 15 }),
                // inline-artwork.epub specifies #60337d. Allow rounding after compositing over the highlight.
                (formula, { r, g, b in
                    abs(Int(r) - 96) <= 2 && abs(Int(g) - 51) <= 2 && abs(Int(b) - 125) <= 2
                }),
                (fallbackImage, { r, g, b in Int(g) > Int(r) + 75 && Int(b) > Int(r) + 75 })
            ]
            for bytes in [native, base, metalBytes] {
                for (object, color) in objectInk {
                    let ink = stride(from: 0, to: bytes.count, by: 4).filter { offset in
                        let pixel = offset / 4
                        let point = CGPoint(x: Double(pixel % width) + 0.5, y: Double(pixel / width) + 0.5)
                        return object.frame.contains(point.bookPoint) && color(bytes[offset], bytes[offset + 1], bytes[offset + 2])
                    }
                    XCTAssertGreaterThan(ink.count, 5, "Missing ink for \(object.label)")
                }
            }
            for (withSpeech, withoutSpeech) in [(base, systemBaseline), (metalBytes, metalBaseline)] {
                let changed = stride(from: 0, to: withSpeech.count, by: 4).filter {
                    withSpeech[$0..<($0 + 4)] != withoutSpeech[$0..<($0 + 4)]
                }
                XCTAssertFalse(changed.isEmpty)
                XCTAssertTrue(changed.allSatisfy { offset in
                    let pixel = offset / 4
                    let point = CGPoint(x: Double(pixel % width) + 0.5, y: Double(pixel / width) + 0.5)
                    return full.highlightRects[0].contains { $0.insetBy(dx: -1, dy: -1).contains(point) }
                })
            }
        }
        await metal.trim()
        XCTAssertEqual(metal.statistics.bytes, 0)
        let cold = MVGFrameTrace()
        let rebuilt = try await MVGFrameTrace.$current.withValue(cold) { try await metal.render(noSpeech) }
        XCTAssertEqual(cold.reuseCounters.plans, 0)
        XCTAssertEqual(cold.reuseCounters.groups, 0)
        XCTAssertTrue(try rgba(rebuilt) == metalBaseline)
    }

    @MainActor
    func testInlineArtworkWholePageFallback() async throws {
        try await checkInlineFallback(direction: nil)
    }

    @MainActor
    private func checkInlineFallback(direction: String?) async throws {
        let pending = try inlineArtworkLayout(pendingImage: true, direction: direction)
        XCTAssertNil(try EBookTextPageSnapshot(EBookNativePage(layout: pending, index: 0)),
                     "Do not publish a snapshot with a missing pending object")
        let layout = try inlineArtworkLayout(direction: direction)
        let page = try XCTUnwrap(EBookTextPageSnapshot(EBookNativePage(layout: layout, index: 0), pixelsPerPoint: 2))
        let system = SystemPageRenderer()
        let expected = try rgba(system.render(page))
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let budget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 1024, inFlight: 1)
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device, budget: budget))
        let result = try await EBookTextPageRenderer(system: { try system.render($0) }, mvg: metal.render).render(page)
        guard case .fallback(.budget) = result.path else { return XCTFail("Expected a complete page fallback") }
        XCTAssertTrue(try rgba(result.output) == expected)

        let bounds = CGRect(origin: .zero, size: layout.pages[0].size.platformSize)
        let objects = layout.accessibilityBlocks(onPage: 0, in: bounds.bookRect)
        let picture = try XCTUnwrap(objects.first(where: \.isImage))
        let equation = try XCTUnwrap(objects.first { $0.formula != nil })
        let available = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        for object in [picture, equation] {
            let otherObject = object.isImage ? equation : picture
            let partial = try XCTUnwrap(EBookTextPageSnapshot(EBookNativePage(layout: layout, index: 0),
                                                             crop: otherObject.frame.platformRect, pixelsPerPoint: 2))
            let error: EBookFallbackReason = object.isImage ? .missingResource : .unsupported
            let recovered = try await EBookTextPageRenderer(system: { try system.render($0) }, mvg: { _ in
                _ = try await available.render(partial)
                throw error
            }).render(page)
            switch (object.isImage, recovered.path) {
            case (true, .fallback(.missingResource)), (false, .fallback(.unsupported)): break
            default: return XCTFail("Expected the entire page after an object failure")
            }
            XCTAssertTrue(try rgba(recovered.output) == expected)
        }
    }

    private func tableArtworkLayout() throws -> EBookLayout {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "horizontal-tables", withExtension: "epub",
                                                  subdirectory: "Fixtures"))
        let book = try FileLayoutBook(source: .archive(Archive(file: url)), paths: ["chapter.xhtml"])
        var appearance = LayoutAppearance(columns: .single)
        appearance.theme = .paper
        return try EBookLayout(package: book, chapter: book.chapter(at: 0),
                               configuration: .init(viewport: .init(width: 480, height: 285), appearance: appearance))
    }

    private func ordinaryTableLayout(_ mode: String, flow: LayoutAppearance.Flow = .paginated) throws -> EBookLayout {
        let rows = (1...26).map { index in
            let number = String(format: "%02d", index)
            let pair = index % 2 == 1 ? "<td rowspan='2'>批次\(number)</td>" : ""
            return "<tr>\(pair)<td id='dock-\(number)'>码头\(number)</td><td>货物\(number)</td></tr>"
        }.joined()
        let markup = """
        <html xmlns="http://www.w3.org/1999/xhtml"><head><style>
        body { writing-mode: \(mode); font-size: 18px }
        th { background-color: #e4ebe8 }
        </style></head><body>
        <p>港口物资记录。</p>
        <table><thead><tr><th>物品</th><th>数量</th></tr></thead>
        <tbody><tr><td>灯笼</td><td>三</td></tr><tr><td>罗盘</td><td>五</td></tr></tbody></table>
        <p>以下是各码头的清单。</p>
        <table><caption>仓库清单</caption>
        <thead><tr><th rowspan="2">批次</th><th colspan="2">装运明细</th></tr>
        <tr><th>码头编号</th><th>货物</th></tr></thead><tbody>\(rows)</tbody></table>
        <p>记录结束。</p></body></html>
        """
        let book = try LayoutBook([markup], standalone: true)
        var appearance = LayoutAppearance(columns: .single)
        appearance.flow = flow
        appearance.theme = .paper
        return try EBookLayout(package: book, chapter: book.chapter(at: 0),
                               configuration: .init(viewport: .init(width: 340, height: 480), appearance: appearance))
    }

    @MainActor
    func testHorizontalTablePageSnapshots() async throws {
        try await checkTablePages(tableArtworkLayout())
    }

    @MainActor
    func testVerticalProseTablePageSnapshots() async throws {
        for mode in ["vertical-rl", "vertical-lr"] {
            let layout = try ordinaryTableLayout(mode)
            XCTAssertEqual(layout.writingMode, mode == "vertical-rl" ? .verticalRightToLeft : .verticalLeftToRight)
            try await checkTablePages(layout)
        }
    }

    @MainActor
    private func checkTablePages(_ layout: EBookLayout) async throws {
        let vertical = layout.writingMode != .horizontal
        let label = "\(layout.writingMode) table"
        let chapter = layout.chapter
        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let coordinator = EBookTextPageRenderer(system: { try system.render($0) }, mvg: metal.render)
        let inlineIndex = try XCTUnwrap(layout.pages.firstIndex { !$0.inlineTables.isEmpty })
        let inline = try XCTUnwrap(layout.pages[inlineIndex].inlineTables.first)
        let indices = layout.pages.indices.filter { layout.pages[$0].table != nil }
        XCTAssertGreaterThan(indices.count, 2)
        XCTAssertTrue(indices.allSatisfy { layout.pages[$0].table?.needsScroll == false })
        let first = try XCTUnwrap(indices.first)
        let continuation = try XCTUnwrap(indices.dropFirst().first)
        let firstTable = try XCTUnwrap(layout.pages[first].table)
        let whole = firstTable.whole
        let tileHeight = min(100, whole.height / 2)
        let detail = try EBookDetailSnapshot(layout: layout, table: whole,
            crop: .init(x: 0, y: tileHeight, width: whole.width, height: tileHeight), pixelsPerPoint: 2)
        let frame = try await metal.frame(detail)
        XCTAssertEqual(frame.height, Int(ceil(tileHeight * 2)))
        let bytes = try frame.bgraBytes() as Data
        XCTAssertTrue(bytes.contains { $0 < 180 }, "Empty table detail tile")
        let nextTable = try XCTUnwrap(layout.pages[continuation].table)
        let header = try XCTUnwrap(firstTable.fragment.cells.first { layout.tableCellText($0) == (vertical ? "码头编号" : "Dock code") })
        for index in indices.dropFirst() {
            let table = try XCTUnwrap(layout.pages[index].table)
            let copy = try XCTUnwrap(table.fragment.cells.first { $0.repeatHeading && $0.source.path == header.source.path })
            XCTAssertEqual(copy.source.range, header.source.range)
            let range = try XCTUnwrap(layout.logicalRange(onPage: index))
            XCTAssertGreaterThan(range.lowerBound, header.source.range.upperBound)
            let start = try XCTUnwrap(chapter.pointSelector(at: range.lowerBound, affinity: .after))
            XCTAssertEqual(layout.pageIndex(forSelector: start), index)
        }
        func isDock(_ cell: EBookTableLayout.PlacedCell) -> Bool {
            !cell.repeatHeading && cell.source.id?.hasPrefix("dock-") == true
        }
        let docks = indices.flatMap { index in
            layout.pages[index].table?.fragment.cells.filter(isDock).compactMap {
                layout.tableCellText($0).components(separatedBy: ", ").last
            } ?? []
        }.sorted()
        let expected = (1...26).map { String(format: vertical ? "码头%02d" : "Dock %02d", $0) }
        XCTAssertEqual(docks, expected)

        func bodyCell(_ fragment: EBookTableLayout.Fragment) throws -> EBookTableLayout.PlacedCell {
            try XCTUnwrap(fragment.cells.first(where: isDock))
        }
        let upper = try bodyCell(firstTable.fragment), lower = try bodyCell(nextTable.fragment)
        let span = upper.source.range.lowerBound..<lower.source.range.upperBound
        let inlineCell = try XCTUnwrap(inline.fragment.cells.first { layout.tableCellText($0).hasSuffix(vertical ? "罗盘" : "Compass") })

        if vertical {
            let rtl = layout.writingMode == .verticalRightToLeft
            let columns = layout.pages[inlineIndex].columns
            let prose = try XCTUnwrap(columns.flatMap(\.lines).first { !inline.frame.intersects($0.bounds) })
            XCTAssertEqual(prose.bounds.midX > inline.frame.midX, rtl)
            XCTAssertEqual(header.rect.midX > upper.rect.midX, rtl)
            let repeated = try XCTUnwrap(nextTable.fragment.cells.first { $0.repeatHeading && $0.source.path == header.source.path })
            XCTAssertEqual(repeated.rect.midX > lower.rect.midX, rtl)
            for cell in [inlineCell, upper, lower] {
                XCTAssertEqual(try XCTUnwrap(cell.lines.first).mode, layout.writingMode)
            }
        }

        for (index, table, cell, selection) in [(inlineIndex, inline, inlineCell, inlineCell.source.range),
                                                 (first, firstTable, upper, span), (continuation, nextTable, lower, span)] {
            let size = layout.pages[index].size
            let bounds = CGRect(origin: .zero, size: size.platformSize)
            let speech = EBookLayout.Highlight(markID: nil, range: cell.source.range, color: .blue)
            let marked = EBookNativePage(layout: layout, index: index, selection: selection, highlights: [speech])
            let quiet = EBookNativePage(layout: layout, index: index, selection: selection)
            let full = try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: marked))
            let crop = table.frame.insetBy(dx: -4, dy: -4).intersection(bounds.bookRect).platformRect
            let cropped = try XCTUnwrap(EBookTextPageSnapshot(marked, crop: crop, pixelsPerPoint: 2))
            let unspoken = try XCTUnwrap(EBookTextPageSnapshot(quiet))
            let selectionCFI = try XCTUnwrap(full.selectionCFI)
            XCTAssertEqual(chapter.logicalRange(for: selectionCFI), selection)
            XCTAssertEqual(cropped.selectionCFI, selectionCFI)
            XCTAssertEqual(chapter.logicalPoint(for: try XCTUnwrap(full.pageStartCFI), affinity: .after),
                           layout.logicalRange(onPage: index)?.lowerBound)
            XCTAssertEqual(full.selectionRects, layout.selectionRects(for: selection, onPage: index).map(\.platformRect))
            XCTAssertEqual(full.highlightRects.flatMap { $0 }, layout.selectionRects(for: speech.range, onPage: index).map(\.platformRect))
            XCTAssertFalse(full.selectionRects.isEmpty)
            XCTAssertFalse(full.highlightRects.flatMap { $0 }.isEmpty)
            let line = try XCTUnwrap(cell.lines.first)
            let point = CGPoint(x: table.frame.minX + line.bounds.midX, y: table.frame.minY + line.bounds.midY)
            let hit = try XCTUnwrap(layout.hit(at: point.bookPoint, onPage: index))
            XCTAssertTrue(cell.source.range.contains(hit.logicalOffset))
            let pointCFI = try XCTUnwrap(chapter.pointSelector(at: hit.logicalOffset, affinity: .after))
            XCTAssertEqual(chapter.logicalPoint(for: pointCFI, affinity: .after), hit.logicalOffset)

            if vertical { XCTAssertEqual(layout.pageIndex(forSelector: pointCFI), index) }

            let normal = try await EBookTextPageRenderer(system: { try system.render($0) }).render(full)
            guard case .system = normal.path else { return XCTFail("Expected system drawing by default") }
            let width = normal.output.width, height = normal.output.height
            let systemBytes = try rgba(normal.output)
            let native = try rgba(width, height) { context in
                context.translateBy(x: 0, y: CGFloat(height))
                context.scaleBy(x: 1, y: -1)
                system.draw(marked, in: context)
            }
            assertFixedPixels(native, systemBytes, label: "\(label) page \(index) native")

            let silent = try await coordinator.render(unspoken)
            guard case .mvg = silent.path else { return XCTFail("Expected a complete Metal table page") }
            let baselines = [try rgba(system.render(unspoken)), try rgba(silent.output)]
            for snapshot in [full, cropped] {
                let output = try await coordinator.render(snapshot)
                guard case .mvg = output.path else { return XCTFail("Unexpected table page fallback") }
                let metalBytes = try rgba(output.output)
                assertFixedPixels(try rgba(system.render(snapshot)), metalBytes,
                                  label: "\(label) page \(index) \(snapshot.pixelsPerPoint)× system/Metal")
                if snapshot.crop == full.crop {
                    let highlightRects = full.highlightRects.flatMap { $0 }
                    for (painted, baseline) in zip([systemBytes, metalBytes], baselines) {
                        let changes = stride(from: 0, to: painted.count, by: 4).filter {
                            painted[$0..<($0 + 4)] != baseline[$0..<($0 + 4)]
                        }
                        XCTAssertFalse(changes.isEmpty)
                        XCTAssertTrue(changes.allSatisfy { offset in
                            let pixel = offset / 4
                            let center = CGPoint(x: Double(pixel % width) + 0.5, y: Double(pixel / width) + 0.5)
                            return highlightRects.contains { $0.insetBy(dx: -1, dy: -1).contains(center) }
                        }, "Narration ink must stay in its source cell")
                    }
                }
            }
            if index != inlineIndex {
                let tableOnly = EBookNativePage(layout: layout, index: index, selection: selection, highlights: [speech],
                                                tableOnly: true)
                let fragment = try XCTUnwrap(EBookTextPageSnapshot(tableOnly))
                XCTAssertEqual(fragment.crop, table.frame.platformRect)
                XCTAssertEqual(fragment.selectionRects, layout.tableSelectionRects(for: selection, onPage: index).map(\.platformRect))
                XCTAssertEqual(fragment.selectionCFI, full.selectionCFI)
                let image = try system.render(fragment)
                let local = try rgba(image.width, image.height) { context in
                    context.translateBy(x: 0, y: CGFloat(image.height))
                    context.scaleBy(x: 1, y: -1)
                    system.draw(tableOnly, in: context)
                }
                let pixels = try rgba(image)
                assertFixedPixels(local, pixels, label: "\(label) fragment \(index) native backing")
                let fragmentOutput = try await coordinator.render(fragment)
                guard case .mvg = fragmentOutput.path else { return XCTFail("Unexpected fragment-local fallback") }
                assertFixedPixels(pixels, try rgba(fragmentOutput.output),
                                  label: "\(label) fragment \(index) 1.0× system/Metal")
            }
        }
    }

    private func verticalProseLayout(_ direction: String, flow: LayoutAppearance.Flow = .paginated) throws -> EBookLayout {
        let paragraph = "清晨的渡口，薄雾沿着河岸慢慢散去。船夫解开缆绳，水面映出两岸的青山。"
        let body = String(repeating: "<p>\(paragraph)</p>", count: 16)
        let markup = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body style="writing-mode: \(direction)">\(body)</body></html>
        """
        let book = try LayoutBook([markup], standalone: true)
        var appearance = LayoutAppearance(columns: .single)
        appearance.flow = flow
        return try EBookLayout(package: book, chapter: book.chapter(at: 0),
                               configuration: .init(viewport: .init(width: 420, height: 340), appearance: appearance))
    }

    @MainActor
    func testHBVerticalRubySnapshots() async throws {
        try await checkVerticalRubySnapshots()
    }

    @MainActor
    func testDecoratedFlowSnapshots() async throws {
        let prose = String(repeating: "Harbor and hills across the water. ", count: 22)
        let book = try LayoutBook(["<div style='margin:6px;padding:10px;background-color:#ccc;border-top:5px solid black;border-bottom:6px solid black'><p>\(prose)</p></div>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 340, height: 290),
                                 appearance: .init(columns: .single)))
        XCTAssertGreaterThan(layout.pages.count, 2)
        for index in layout.pages.indices {
            let box = try XCTUnwrap(layout.flowBoxFragments(onPage: index).first)
            XCTAssertEqual(box.borders[.top] != nil, index == 0)
            XCTAssertEqual(box.borders[.bottom] != nil, index == layout.pages.count - 1)
            let start = try XCTUnwrap(layout.logicalRange(onPage: index)).lowerBound
            let range = start..<(start + 2)
            try await checkVerticalInlinePage(layout: layout, frames: [box.rect].map(\.platformRect), selection: range,
                                              spoken: range, label: "box \(index)", index: index)
        }
    }

    @MainActor
    func testFigureSnapshots() async throws {
        let image = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80"><rect width="120" height="80" fill="navy"/></svg>"#.utf8)
        let linked = try LayoutBook(["""
        <p><a href="https://example.invalid/map"><img src="art.svg" style="float:left;width:90px"/></a>
        <img src="art.svg" style="float:right;width:88px"/>Harbor traffic in summer. Along the shore.</p>
        """], images: ["art.svg": image])
        let chapter = try linked.chapter(at: 0)
        let pair = try EBookLayout(package: linked, chapter: chapter, configuration: .init(
            viewport: .init(width: 520, height: 340), appearance: .init(columns: .single)))
        let images = pair.pages[0].floatingImages
        XCTAssertEqual(images.count, 2)
        let first = try XCTUnwrap(images.first).rect
        XCTAssertEqual(pair.graphicalLink(at: .init(x: first.midX, y: first.midY), onPage: 0),
                       .web(try XCTUnwrap(URL(string: "https://example.invalid/map"))))
        let harbor = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "Harbor")))
        let summer = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "summer")))
        try await checkVerticalInlinePage(layout: pair, frames: images.map(\.rect.platformRect), selection: harbor, spoken: summer,
                                         label: "two floats")
        for side in ["left", "right", "span"] {
            let span = side == "span"
            let style = span ? "column-span:all" : "float:\(side);width:135px"
            let book = try LayoutBook(["""
            <figure style="\(style)"><img src="art.svg"/><figcaption>River</figcaption></figure>
            <p>Near the shore we watched the water rise until the boat was afloat.</p>
            """], images: ["art.svg": image])
            let chapter = try book.chapter(at: 0)
            let layout = try EBookLayout(package: book, chapter: chapter,
                configuration: .init(viewport: .init(width: span ? 680 : 460, height: 420),
                                     appearance: .init(columns: span ? .double : .single)))
            let page = layout.pages[0]
            let art = try XCTUnwrap(span ? page.spanningImages.first?.rect : page.floatingImages.first?.rect)
            let name = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "River")))
            let rect = try XCTUnwrap(layout.selectionRects(for: name, onPage: 0).first)
            XCTAssertGreaterThanOrEqual(rect.minY, art.maxY - 1)
            let prose = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "Near")))
            try await checkVerticalInlinePage(layout: layout, frames: [art].map(\.platformRect), selection: name,
                                             spoken: prose, label: "figure \(side)")
        }
    }

    @MainActor
    func testSingleColumnIllustrationAboveContinuation() async throws {
        let image = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="2000" height="1387"><rect width="2000" height="1387" fill="navy"/></svg>"#.utf8)
        let book = try LayoutBook(["<div><img src='map.svg' style='width:100%' alt='map'/></div>",
                                   "<p>Afternoon.</p>"], images: ["map.svg": image])
        let chapter = try book.chapter(at: 0)
        let layout = try EBookLayout.paginatedSection(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 812, height: 907), appearance: .init(columns: .single)),
            imageDimensions: EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book))
        let continuation = try XCTUnwrap(layout.pages[0].continuation)
        let snapshot = try XCTUnwrap(EBookTextSpreadSnapshot(
            leading: EBookNativePage(layout: layout, index: 0),
            following: EBookNativePage(layout: continuation.layout, index: 0), pixelsPerPoint: 2))
        let top = snapshot.leaves[0].region
        let bottom = snapshot.leaves[1].region
        XCTAssertLessThanOrEqual(top.maxY, bottom.minY)
        XCTAssertEqual(snapshot.locatePoint(.init(x: top.minX + 1, y: top.minY + 1))?.leaf.spineIndex, 0)
        XCTAssertEqual(snapshot.locatePoint(.init(x: bottom.minX + 1, y: bottom.minY + 1))?.leaf.spineIndex, 1)
        let frame = try await EBookMetalSurface().displayFrame(.spread(snapshot))
        XCTAssertEqual(frame.width, 1624)
        XCTAssertEqual(frame.height, 1814)
    }

    @MainActor
    func testIllustrationContinuationSnapshots() async throws {
        let image = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80"><rect width="120" height="80" fill="navy"/></svg>"#.utf8)
        let book = try LayoutBook(["<p>Morning.</p>", "<p><img src='map.svg' alt='map'/></p>", "<p>Afternoon.</p>"],
                                  images: ["map.svg": image])
        let layout = try spreadSection(book, 0)
        XCTAssertEqual(layout.followingIllustrationSection, 1)
        let continuation = try XCTUnwrap(layout.followingContinuation)
        XCTAssertEqual(continuation.layout.chapter.spineIndex, 2)
        let leading = EBookNativePage(layout: layout, index: 0)
        let next = EBookNativePage(layout: continuation.layout, index: 0, fillsPaper: false)
        let snapshot = try XCTUnwrap(EBookTextSpreadSnapshot(leading: leading, following: next))
        let rect = layout.pages[0].illustrationBounds
        XCTAssertTrue(snapshot.leaves[0].frame.contains(rect.platformRect))
        XCTAssertFalse(continuation.frame.intersects(rect))
        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let cpu = try rgba(system.render(snapshot))
        let gpu = try await metal.render(snapshot)
        assertFixedPixels(cpu, try rgba(gpu), label: "standalone illustration spread")
        try await checkSpreadFallback(leading: leading, following: next)
    }

    @MainActor
    func testComplexChapterCompositions() async throws {
        let image = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="32" height="20"><rect width="32" height="20" fill="navy"/></svg>"#.utf8)
        var previous: EBookTextPageSnapshot?
        for direction in ["horizontal-tb", "vertical-rl", "vertical-lr"] {
            let horizontal = direction == "horizontal-tb"
            let rtl = direction == "vertical-rl"
            let digits = horizontal ? "12" : "<span style='text-combine-upright:all'>12</span>"
            let start = "<html xmlns='http://www.w3.org/1999/xhtml'><body style='writing-mode:\(direction)'>"
            var book = try LayoutBook([
                start + "<p>朝の<ruby>東京<rt>とうきょう</rt></ruby>\(digits)<img src='art.svg'/>港口</p></body></html>",
                start + "<p>終点<math xmlns='http://www.w3.org/1998/Math/MathML'><mi>x</mi></math></p><table><tr><td>駅</td></tr></table></body></html>"
            ], standalone: true, images: ["art.svg": image])
            book.readingDirection = rtl ? "rtl" : "ltr"
            func layout(_ index: Int, scroll: Bool) throws -> EBookLayout {
                let chapter = try book.chapter(at: index)
                var appearance = LayoutAppearance(columns: scroll ? .single : .double)
                appearance.flow = scroll ? .scrolled : .paginated
                let size = CGSize(width: scroll ? 420 : 840, height: 330)
                return try EBookLayout.paginatedSection(package: book, chapter: chapter,
                    configuration: .init(viewport: size.bookSize, appearance: appearance),
                    imageDimensions: EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book))
            }
            let host = try layout(0, scroll: false)
            let next = try XCTUnwrap(host.followingContinuation).layout
            let a = try XCTUnwrap(Range((host.chapter.text.string as NSString).range(of: "港口")))
            let b = try XCTUnwrap(Range((next.chapter.text.string as NSString).range(of: "終点")))
            let first = EBookNativePage(layout: host, index: 0, selection: a.lowerBound..<host.chapter.text.length)
            let second = EBookNativePage(layout: next, index: 0, selection: 0..<b.upperBound, fillsPaper: false)
            try await checkSpread(first, second, rtl: rtl, mixed: false, direction: "complex \(direction)",
                                  leadingSpeech: a, followingSpeech: b)
            try await checkSpreadFallback(leading: first, following: second)
            let layouts = try [layout(0, scroll: true), layout(1, scroll: true)]
            func capture(_ speaking: Int?) throws -> [EBookTextPageSnapshot] {
                try layouts.enumerated().map { index, item in
                    let marks: [EBookLayout.Highlight] = speaking == index ? [.init(markID: nil, range: index == 0 ? a : b, color: .blue)] : []
                    let page = EBookNativePage(layout: item, index: 0, selection: index == 0 ? first.selection : second.selection, highlights: marks)
                    return try XCTUnwrap(EBookTextPageSnapshot(continuous: page))
                }
            }
            let pages = try capture(0)
            if let previous {
                XCTAssertThrowsError(try EBookTextViewportSnapshot(pages: [previous, pages[0]], leadingOffset: 0,
                    size: CGSize(width: 320, height: 260)), "Incompatible scroll axes must stay native")
            }
            previous = pages[1]
            let total = pages.reduce(CGFloat.zero) { $0 + (horizontal ? $1.crop.height : $1.crop.width) }
            let size = horizontal ? CGSize(width: 420, height: total - 8) : CGSize(width: total - 8, height: 330)
            func view(_ pages: [EBookTextPageSnapshot], _ offset: CGFloat, _ scale: CGFloat) throws -> EBookTextViewportSnapshot {
                try .init(pages: pages, leadingOffset: offset, size: size, pixelsPerPoint: scale)
            }
            let visible = try view(pages, 0, 1)
            XCTAssertEqual(visible.fragments.map(\.placement.page.spineIndex), [0, 1])
            for (index, fragment) in visible.fragments.enumerated() {
                let rect = try XCTUnwrap(fragment.selectionRects.first)
                let hit = try XCTUnwrap(visible.locate(CGPoint(x: rect.midX, y: rect.midY)))
                XCTAssertEqual(hit.page.spineIndex, index)
                XCTAssertEqual(layouts[index].chapter.logicalRange(for: try XCTUnwrap(hit.page.selectionCFI)), hit.page.selectionRange)
            }
            try await checkScrollingPixels(visible, view(capture(1), 0, 1), view(pages, 0.5, 2),
                                           view(pages, 4.5, 2), view(capture(nil), 0, 1), direction: "complex \(direction)")
        }
    }

    @MainActor
    func testFixedPageInteractiveTextSnapshots() async throws {
        let size = CGSize(width: 320, height: 200)
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: XCTUnwrap(MTLCreateSystemDefaultDevice())))
        let system = SystemPageRenderer()
        for markup in ["<p>Native text remains readable.</p>",
                       "<svg xmlns='http://www.w3.org/2000/svg' width='300' height='180'><text x='40' y='66' transform='rotate(8 40 66)' fill='navy'>Native text</text></svg>"] {
            let book = try LayoutBook([markup], fixed: size)
            let chapter = try book.chapter(at: 0)
            let layout = try EBookLayout(package: book, chapter: chapter,
                                         configuration: .init(viewport: size.bookSize, appearance: .init()))
            let range = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "Native")))
            let spoken = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "text")))
            let page = EBookNativePage(layout: layout, index: 0, selection: range,
                                        highlights: [.init(markID: nil, range: spoken, color: .blue)])
            for scale: CGFloat in [1, 2] {
                let snap = try XCTUnwrap(EBookFixedPageSnapshot(page, pixelsPerPoint: scale), markup)
                XCTAssertEqual(chapter.logicalRange(for: try XCTUnwrap(snap.selectionCFI)), range)
                XCTAssertEqual(snap.selectionRects, layout.selectionRects(for: range, onPage: 0).map(\.platformRect))
                XCTAssertEqual(snap.highlightRects, [layout.selectionRects(for: spoken, onPage: 0).map(\.platformRect)])
                let cell = try XCTUnwrap(snap.selectionRects.first)
                let point = try XCTUnwrap(snap.pagePoint(at: CGPoint(x: cell.midX, y: cell.midY)))
                let hit = try XCTUnwrap(layout.hit(at: point.bookPoint, onPage: 0))
                XCTAssertTrue(range.contains(hit.logicalOffset))
                let cpu = try system.render(snap)
                let reference = try rgba(cpu.width, cpu.height) { context in
                    context.setShouldSmoothFonts(false)
                    context.translateBy(x: 0, y: CGFloat(cpu.height))
                    context.scaleBy(x: scale, y: -scale)
                    system.draw(page, in: context)
                }
                let gpu = try await metal.render(snap)
                let pixels = try rgba(cpu)
                assertFixedPixels(reference, pixels, label: "fixed text native \(scale)")
                assertFixedPixels(pixels, try rgba(gpu), label: "fixed text Metal \(scale)")
            }
        }
    }

    @MainActor
    func testFixedPageGroupsAndPanels() async throws {
        let system = SystemPageRenderer()
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: XCTUnwrap(MTLCreateSystemDefaultDevice())))
        func page(_ style: String, size: CGSize, crop: CGRect? = nil) throws -> EBookFixedPageSnapshot? {
            let markup = """
            <svg xmlns="http://www.w3.org/2000/svg" width="120" height="100">
            <defs><mask id="m"><rect width="60" height="90" fill="white"/></mask>
            <filter id="b"><feGaussianBlur stdDeviation="3"/></filter></defs>
            <rect width="120" height="100" fill="yellow"/>
            <g \(style)><rect x="12" y="12" width="60" height="60" fill="blue"/>
            <rect x="40" y="40" width="65" height="45" fill="red"/></g></svg>
            """
            let book = try LayoutBook([markup], fixed: size)
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                                         configuration: .init(viewport: size.bookSize, appearance: .init()))
            let native = EBookNativePage(layout: layout, index: 0)
            guard let snapshot = try EBookFixedPageSnapshot(native, crop: crop) else { return nil }
            if crop == nil {
                let image = try system.render(snapshot)
                let bytes = try rgba(image.width, image.height) { canvas in
                    canvas.translateBy(x: 0, y: CGFloat(image.height))
                    canvas.scaleBy(x: 1, y: -1)
                    system.draw(native, in: canvas)
                }
                assertFixedPixels(bytes, try rgba(image), label: "group \(style) native")
            }
            return snapshot
        }
        let size = CGSize(width: 160, height: 110)
        for style in ["mask='url(#m)'", "filter='url(#b)'"] {
            XCTAssertNil(try page(style, size: size), "Unsupported groups must retain the complete native page")
        }
        let left = try XCTUnwrap(page("opacity='0.5'", size: size))
        let right = try XCTUnwrap(page("style='mix-blend-mode:multiply'", size: CGSize(width: 140, height: 160)))
        let panel = try XCTUnwrap(page("opacity='0.5'", size: size, crop: CGRect(x: 10, y: 10, width: 90, height: 72)))
        for stacked in [false, true] {
            let origin = stacked ? CGPoint(x: 0, y: 112) : CGPoint(x: 162, y: 0)
            let placements = [EBookFixedViewportSnapshot.Placement(page: left, origin: .zero),
                              .init(page: right, origin: origin)]
            for scale: CGFloat in [1, 2] {
                let viewport = CGRect(x: 4, y: 6, width: stacked ? 156 : 296, height: stacked ? 260 : 154)
                let snapshot = try EBookFixedViewportSnapshot(placements: placements, viewport: viewport, pixelsPerPoint: scale)
                let probe = CGPoint(x: origin.x + 20, y: origin.y + 30)
                XCTAssertEqual(snapshot.locate(probe)?.pagePoint, CGPoint(x: 24, y: 36))
                XCTAssertNil(snapshot.locate(stacked ? CGPoint(x: 12, y: 105) : CGPoint(x: 157, y: 12)))
                let cpu = try rgba(system.render(snapshot))
                let gpu = try await metal.render(snapshot)
                assertFixedPixels(cpu, try rgba(gpu), label: "fixed pair \(stacked) \(scale)")
                let fallback = EBookFixedViewportRenderer(system: { try system.render($0) }, mvg: { _ in
                    _ = try await metal.render(left)
                    throw EBookFallbackReason.unsupported
                })
                let restored = try await fallback.render(snapshot)
                guard case .fallback(.unsupported) = restored.path else { return XCTFail("Partial fixed spread") }
                XCTAssertTrue(try rgba(restored.output) == cpu)
            }
        }
        let solo = try EBookFixedViewportSnapshot(placements: [.init(page: panel, origin: .zero)],
                                                 viewport: CGRect(x: 6, y: 4, width: 140, height: 76))
        XCTAssertEqual(solo.locate(.zero)?.pagePoint, CGPoint(x: 16, y: 14))
        XCTAssertNil(solo.locate(CGPoint(x: 100, y: 10)))
        assertFixedPixels(try rgba(system.render(solo)), try await rgba(metal.render(solo)), label: "fixed panel")
    }

    @MainActor
    func testQuartzPositionedGlyphsWithTransparentCrop() throws {
        let book = try LayoutBook(["<p style='font-family:Helvetica;color:#145589'>office e\u{301} <u>AVATAR</u> test</p>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 420, height: 330),
                                 appearance: .init(columns: .single)))
        let native = EBookNativePage(layout: layout, index: 0, fillsPaper: false)
        let system = SystemPageRenderer()
        for scale in [1.0, 2.0] {
            let snapshot = try XCTUnwrap(EBookTextPageSnapshot(native,
                crop: CGRect(x: 48, y: 12, width: 280, height: 160), pixelsPerPoint: scale))
            let (control, _) = try system.profile(snapshot, batch: false)
            let (image, stats) = try system.profile(snapshot, batch: true)
            XCTAssertGreaterThan(stats.glyphs, 0)
            let first = try rgba(control), second = try rgba(image)
            assertFixedPixels(first, second, label: "Quartz crop \(scale)")
            let alpha = stride(from: 3, to: first.count, by: 4)
            let ink = alpha.reduce(0) { $0 + Int(first[$1]) }
            XCTAssertGreaterThan(ink, 0)
            let actual = alpha.reduce(0) { $0 + Int(second[$1]) }
            XCTAssertEqual(Double(actual), Double(ink), accuracy: Double(ink) * 0.05)
            XCTAssertTrue(try rgba(system.render(snapshot)) == second)
        }
    }

    @MainActor
    func testCachedBookGlyphsAndPhase() async throws {
        let engine = try EBookMetalPageRenderer.makeDefault()
        let system = SystemPageRenderer()
        for mode in ["horizontal-tb", "vertical-rl", "vertical-lr"] {
            let layout: EBookLayout
            if mode == "horizontal-tb" {
                let book = try LayoutBook(["<p>office e\u{301} 中文 😀 café A\u{30A}x</p>"])
                layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                    configuration: .init(viewport: .init(width: 420, height: 340),
                                         appearance: .init(columns: .single)))
            } else {
                layout = try verticalProseLayout(mode)
            }
            let page = try XCTUnwrap(EBookTextPageSnapshot(EBookNativePage(layout: layout, index: 0), pixelsPerPoint: 1.5))
            let expected = try rgba(system.render(page))
            let initial = try await rgba(engine.render(page))
            assertFixedPixels(expected, initial, label: mode)
            let trace = MVGFrameTrace()
            let warm = try await MVGFrameTrace.$current.withValue(trace) { try await engine.render(page) }
            XCTAssertTrue(try rgba(warm) == initial)
            XCTAssertGreaterThan(trace.instanceCounters.buffered, 0, mode)
            XCTAssertEqual(trace.instanceCounters.boundsQueries, 0, mode)
            if mode == "horizontal-tb" {
                XCTAssertTrue(stride(from: 0, to: initial.count, by: 4).contains {
                    abs(Int(initial[$0]) - Int(initial[$0 + 2])) > 80
                })
            }
        }
    }

    #if FIXED_PAGE_QA
    @MainActor
    func testCaptureBookReview() async throws {
        let capture = try ReviewCapture()
        reviewCapture = capture
        defer { reviewCapture = nil }
        try await testRealBookWindowProfile()
        try capture.publish()
    }
    #endif

    // Local, opt-in books. Never check the source archives into Fixtures.
    @MainActor
    func testHBAtlasProse() async throws {
        let book = try LayoutBook(["<p>Office Café Cafe\u{301} 中文 · punctuation and spacing.</p><p>Second line.</p>"])
        let chapter = try book.chapter(at: 0)
        let appearance = LayoutAppearance(columns: .single)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 480, height: 320), appearance: appearance))
        let engine = try EBookMetalPageRenderer.makeDefault()
        let system = SystemPageRenderer()
        let plain = EBookNativePage(layout: layout, index: 0)
        let marked = EBookNativePage(layout: layout, index: 0, selection: 0..<6,
                                    highlights: [.init(markID: nil, range: 7..<11, color: .blue)])
        for scale: CGFloat in [1, 2] {
            let sheet = try XCTUnwrap(EBookTextPageSnapshot(plain, pixelsPerPoint: scale))
            let trace = MVGFrameTrace()
            let first = try await MVGFrameTrace.$current.withValue(trace) { try await engine.render(sheet) }
            XCTAssertGreaterThan(trace.counters.misses, 0)
            let saved = try rgba(first)
            assertFixedPixels(try rgba(system.render(sheet)), saved, label: "HB atlas \(scale)")
            let warm = MVGFrameTrace()
            let second = try await MVGFrameTrace.$current.withValue(warm) { try await engine.render(sheet) }
            XCTAssertEqual(warm.counters.misses, 0)
            XCTAssertEqual(try rgba(first), try rgba(second))
            let overlay = try XCTUnwrap(EBookTextPageSnapshot(marked, pixelsPerPoint: scale))
            XCTAssertFalse(overlay.selectionRects.isEmpty)
            XCTAssertFalse(overlay.highlightRects.flatMap { $0 }.isEmpty)
            XCTAssertEqual(overlay.pageStartCFI, sheet.pageStartCFI)
            let image = try await engine.render(overlay)
            assertFixedPixels(try rgba(system.render(overlay)), try rgba(image), label: "HB marked \(scale)")
            await engine.trim()
            XCTAssertEqual(try rgba(first), saved, "A published image must survive newer frames and trim")
        }
    }

    @MainActor
    func testRealBookWindowProfile() async throws {
        try await profileSamples(singlePage: false)
    }

    @MainActor
    func testRealBookSinglePageProfile() async throws {
        try await profileSamples(singlePage: true)
    }

    @MainActor
    func testHBAtlasImageStorage() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let book = try LayoutBook(["<p>Uneven width. 中文字形 and Latin letters.</p>"])
        let chapter = try book.chapter(at: 0)
        let appearance = LayoutAppearance(columns: .single)
        let engine = try EBookMetalPageRenderer(renderer: MVGRenderer(device: device))
        for width in [512, 513] {
            let layout = try EBookLayout(package: book, chapter: chapter, configuration: .init(
                viewport: .init(width: Double(width), height: 320), appearance: appearance))
            let sheet = try XCTUnwrap(EBookTextPageSnapshot(EBookNativePage(layout: layout, index: 0), pixelsPerPoint: 1))
            let before = engine.statistics
            let image = try await engine.render(sheet)
            let after = engine.statistics
            let aligned = (width * 4).isMultiple(of: device.minimumLinearTextureAlignment(for: .bgra8Unorm))
            let shared = aligned && device.hasUnifiedMemory && device.supportsFamily(.apple4)
            XCTAssertEqual(after.sharedImages - before.sharedImages, shared ? 1 : 0)
            XCTAssertEqual(after.readbacks - before.readbacks, shared ? 0 : 1)
            XCTAssertEqual(image.width, width)
            await engine.trim()
            assertFixedPixels(try rgba(SystemPageRenderer().render(sheet)), try rgba(image), label: "HB width \(width)")
        }
    }

    #if FIXED_PAGE_QA
    @MainActor
    func testCaptureMatchedProse() async throws {
        let capture = try ReviewCapture()
        reviewCapture = capture
        defer { reviewCapture = nil }
        try await testMatchedProseProfile()
        try capture.publish(expected: 4)
    }
    #endif

    @MainActor
    func testMatchedProseProfile() async throws {
        let root = ProcessInfo.processInfo.environment["EBOOK_REAL_PROFILE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.module.url(forResource: "Bench", withExtension: "otf", subdirectory: "Fixtures")?.deletingLastPathComponent()
        guard let root, FileManager.default.fileExists(atPath: root.appendingPathComponent("Bench.otf").path)
        else { throw XCTSkip("Supply Bench.otf and both local EPUBs") }
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let size = CGSize(width: 1032, height: 1376)
        let system = SystemPageRenderer()
        var fills = [String: (Int, CGFloat, CGFloat)]()
        for (name, _) in FileLayoutBook.matchedBooks {
            let (book, chapter) = try FileLayoutBook.matched(root: root, name: name)
            var control: CGImage?
            var cpu = 0.0
            let appearance = LayoutAppearance(columns: .single)
            let css = EBookCSS(chapter: chapter, publication: book, viewport: .init(width: size.width, height: size.height))
            let style = try EBookTypography(chapter: chapter, stylesheet: css, appearance: appearance, publication: book)
            let attrs = style.attributed.attributes(at: 0, effectiveRange: nil)
            let font = try XCTUnwrap(attrs[.ebookHBFont] as? EBookHBFont)
            XCTAssertEqual(style.embeddedFonts.count, 1)
            XCTAssertEqual(font.size, 24, accuracy: 0.01)
            print("Matched font HB size=\(font.size)")
            let layout = try EBookLayout(package: book, chapter: chapter,
                configuration: .init(viewport: size.bookSize, appearance: appearance))
            XCTAssertGreaterThan(layout.pages.count, 1)
            let lines = try XCTUnwrap(layout.pages.first).columns.flatMap(\.lines)
            XCTAssertTrue(lines.allSatisfy { $0.textBackend == .harfBuzz })
            XCTAssertGreaterThan(lines.count, 20)
            let pitch = try (XCTUnwrap(lines.last).baseline.y - XCTUnwrap(lines.first).baseline.y) / CGFloat(lines.count - 1)
            let width = lines.reduce(CGFloat.zero) { $0 + $1.bounds.width } / CGFloat(lines.count)
            let range = try XCTUnwrap(layout.logicalRange(onPage: 0))
            print("Matched \(name) HB lines=\(lines.count) pitch=\(pitch) width=\(width) chars=\(range.count)")
            if let other = fills["HB"] {
                XCTAssertEqual(lines.count, other.0)
                XCTAssertEqual(pitch, other.1, accuracy: 0.1)
                XCTAssertEqual(width, other.2, accuracy: 0.02 * size.width)
            }
            fills["HB"] = (lines.count, pitch, width)
            let snapshot = try XCTUnwrap(EBookTextPageSnapshot(EBookNativePage(layout: layout, index: 0), pixelsPerPoint: 2))
            for step in 0..<4 {
                let start = CACurrentMediaTime()
                let (image, stats) = try system.profile(snapshot, batch: false)
                let elapsed = (CACurrentMediaTime() - start) * 1000
                if step == 0 { control = image }
                print("Matched \(name) system step=\(step) ms=\(elapsed) setup=\(stats.setup) paths=\(stats.paths) fill=\(stats.fill) publish=\(stats.publish) count=\(stats.pathCount)")
            }
            let reference = try XCTUnwrap(control)
            let pixels = try rgba(reference)
            XCTAssertGreaterThan(stride(from: 0, to: pixels.count, by: 4).filter { pixels[$0] < 160 }.count, pixels.count / 400)
            var batchControl: CGImage?
            for step in 0..<8 {
                let start = CACurrentMediaTime()
                let (image, stats) = try system.profile(snapshot, batch: true)
                let elapsed = (CACurrentMediaTime() - start) * 1000
                if step == 0 { batchControl = image; cpu = elapsed }
                print("Matched \(name) quartz step=\(step) ms=\(elapsed) setup=\(stats.setup) prepare=\(stats.prepare) show=\(stats.show) publish=\(stats.publish) batches=\(stats.batches) glyphs=\(stats.glyphs) paths=\(stats.pathCount)")
                XCTAssertGreaterThan(stats.glyphs, 0)
                XCTAssertEqual(stats.pathCount, 0)
            }
            let batchImage = try XCTUnwrap(batchControl)
            let batchPixels = try rgba(batchImage)
            assertFixedPixels(pixels, batchPixels, label: "Quartz \(name)")
            XCTAssertTrue(try rgba(system.render(snapshot)) == batchPixels)
            var misses = Int.max
            for snap in [false, true] {
                let engine = try EBookMetalPageRenderer(renderer: MVGRenderer(device: device), quantizeHB: snap)
                let id = name + (snap ? "-phase-1" : "-phase-0")
                for step in 0..<4 {
                    let trace = MVGFrameTrace()
                    let start = CACurrentMediaTime()
                    let image = try await MVGFrameTrace.$current.withValue(trace) { try await engine.render(snapshot) }
                    let elapsed = (CACurrentMediaTime() - start) * 1000
                    let counts = trace.counters
                    let timings = trace.milliseconds
                    let stages: [MVGFrameTrace.Stage] = [.compile, .glyphs, .packing, .warm, .resources, .upload,
                        .encode, .wait, .commitCPU, .submitToGPU, .gpu, .gpuToCallback, .resume]
                    let details = stages.map { "\($0.rawValue)=\(timings[$0] ?? 0)" }.joined(separator: " ")
                    print("Matched \(id) step=\(step) ms=\(elapsed) shared=\(engine.statistics.sharedImages) " +
                          "hits=\(counts.hits) misses=\(counts.misses) computed=\(trace.computedGlyphs) starts=\(trace.queueStarts) " + details)
                    XCTAssertEqual(counts.submissions, 1)
                    XCTAssertEqual(counts.atlasBytes, 0)
                    if step > 0 {
                        XCTAssertEqual(trace.queueStarts, 0)
                        XCTAssertEqual(trace.computedGlyphs, 0)
                    } else {
                        XCTAssertGreaterThan(trace.computedGlyphs, 0)
                    }
                    XCTAssertGreaterThan(trace.directGlyphBatches, 0)
                    if step == 0 {
                        XCTAssertGreaterThan(counts.misses, 0)
                        XCTAssertLessThan(counts.misses, misses)
                        misses = counts.misses
                        let actual = try rgba(image)
                        assertFixedPixels(pixels, actual, label: id)
                        assertFixedPixels(batchPixels, actual, label: "Quartz vs Metal " + id)
                        #if FIXED_PAGE_QA
                        try reviewCapture?.save(id, batchImage, image, batchPixels, actual, cpu: cpu,
                                                elapsed: elapsed, trace: trace)
                        #endif
                    } else {
                        XCTAssertEqual(counts.misses, 0)
                    }
                }
            }
        }
    }

    @MainActor
    private func profileSamples(singlePage: Bool) async throws {
        let samples = [
            ("English", "text/part0002.html"),
            ("Chinese", "OEBPS/Text/part0011.xhtml")
        ]
        let directory = ProcessInfo.processInfo.environment["EBOOK_REAL_PROFILE_DIR"]
        func source(_ name: String) -> URL? {
            if let directory { return URL(fileURLWithPath: directory).appendingPathComponent(name + ".epub") }
            return Bundle.module.url(forResource: name, withExtension: "epub", subdirectory: "Fixtures")
        }
        guard source("English") != nil else { throw XCTSkip("Supply the local EBOOK_REAL_PROFILE_DIR archives") }
        for (name, path) in samples {
            let url = try XCTUnwrap(source(name))
            let book = FileLayoutBook(source: .archive(try Archive(file: url)), paths: [path])
            if singlePage {
                try await profileSinglePage(book, name: name)
            } else {
                try await profileBook(book, name: name)
            }
        }
    }

    @MainActor
    private func profileSinglePage(_ book: FileLayoutBook, name: String) async throws {
        let chapter = try book.chapter(at: 0)
        let dimensions = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        let size = CGSize(width: 1032, height: 1376)
        let appearance = LayoutAppearance(columns: .single)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: size.bookSize, appearance: appearance), imageDimensions: dimensions)
        if name == "Chinese" {
            // The dashed heading border requires the vector compositor. Keep
            // its full pixel comparison in addition to the pure prose probe.
            XCTAssertFalse(layout.flowBoxFragments(onPage: 0).isEmpty)
            try await profileContent(layout, name: name, index: 0, decorated: true)
        }
        try await profileContent(layout, name: name, index: 1, decorated: false)
    }

    @MainActor
    private func profileContent(_ layout: EBookLayout, name: String, index: Int, decorated: Bool) async throws {
        let inline = try EBookTextPageSnapshot(paginatedInline: EBookNativePage(layout: layout, index: index))
        XCTAssertEqual(inline != nil, decorated)
        let lines = try XCTUnwrap(layout.pages.dropFirst(index).first).columns.flatMap(\.lines)
        let range = try XCTUnwrap(layout.logicalRange(onPage: index))
        print("SingleContent \(name) HB page=\(index) lines=\(lines.count) range=\(range)")
        XCTAssertGreaterThan(lines.count, 10)
        XCTAssertGreaterThan(range.count, 500)
        XCTAssertTrue(lines.allSatisfy { $0.textBackend == .harfBuzz })
        let snapshot = try XCTUnwrap(EBookTextPageSnapshot(EBookNativePage(layout: layout, index: index), pixelsPerPoint: 2))
        let system = SystemPageRenderer()
        for step in 0..<4 {
            let start = CACurrentMediaTime()
            let image = try system.render(snapshot)
            let elapsed = (CACurrentMediaTime() - start) * 1000
            XCTAssertEqual(image.width, 2064)
            XCTAssertEqual(image.height, 2752)
            print("Single \(name) hbSystem step=\(step) total=\(elapsed)")
        }

        let reference = try rgba(system.render(snapshot))
        let ink = stride(from: 0, to: reference.count, by: 4).filter { reference[$0] < 160 }.count
        print("SingleInk \(name) pixels=\(ink)")
        XCTAssertGreaterThan(ink, reference.count / 400, "Reject missing body glyphs")
        let engine = try EBookMetalPageRenderer.makeDefault()
        for step in 0..<4 {
            let trace = MVGFrameTrace()
            let begin = CACurrentMediaTime()
            let image = try await MVGFrameTrace.$current.withValue(trace) { try await engine.render(snapshot) }
            let elapsed = (CACurrentMediaTime() - begin) * 1000
            let times = trace.milliseconds
            let fields = MVGFrameTrace.Stage.allCases.map { "\($0.rawValue)=\(times[$0] ?? 0)" }
            print("Single \(name) hbMetal step=\(step) total=\(elapsed) stamps=\(trace.counters.misses) direct=\(trace.directGlyphBatches) " + fields.joined(separator: " "))
            XCTAssertGreaterThan(trace.counters.submissions, 0)
            if !decorated { XCTAssertGreaterThan(trace.directGlyphBatches, 0) }
            if step == 0 { XCTAssertGreaterThan(trace.counters.misses, 0) }
            assertFixedPixels(reference, try rgba(image), label: "\(name) HB Metal \(step)")
        }
    }

    @MainActor
    private func profileBook(_ book: FileLayoutBook, name: String) async throws {
        let chapter = try book.chapter(at: 0)
        let dimensions = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        let size = CGSize(width: 1032, height: 1376)
        #if os(iOS)
        let screen = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first)
        print("BookScreen native=\(screen.nativeBounds) points=\(screen.bounds) scale=\(screen.scale)")
        XCTAssertEqual(min(screen.nativeBounds.width, screen.nativeBounds.height), size.width * 2)
        XCTAssertEqual(max(screen.nativeBounds.width, screen.nativeBounds.height), size.height * 2)
        XCTAssertEqual(screen.scale, 2)
        #endif
        func pages(scrolling: Bool) throws -> [EBookTextPageSnapshot] {
            var appearance = LayoutAppearance(columns: .single)
            if scrolling { appearance.flow = .scrolled }
            let layout = try EBookLayout(package: book, chapter: chapter,
                configuration: .init(viewport: size.bookSize, appearance: appearance), imageDimensions: dimensions)
            print("RealBook \(name) scroll=\(scrolling) pages=\(layout.pages.count) images=\(dimensions.count)")
            XCTAssertGreaterThanOrEqual(layout.pages.count, 3)
            return try (0..<3).map { index in
                let input = EBookNativePage(layout: layout, index: index)
                let result = try XCTUnwrap(scrolling ? EBookTextPageSnapshot(continuous: input, pixelsPerPoint: 2)
                                                       : EBookTextPageSnapshot(input, pixelsPerPoint: 2))
                print("RealBook \(name) index=\(index) range=\(String(describing: layout.logicalRange(onPage: index)))")
                return result
            }
        }
        let sheets = try pages(scrolling: false)
        let scroll = try pages(scrolling: true)
        let system = SystemPageRenderer()
        let engine = try EBookMetalPageRenderer.makeDefault()
        let window = EBookMetalSurface(renderer: engine)
        var adjacent: (index: Int, trace: MVGFrameTrace)?
        var previous = -1
        func check(_ frame: EBookMetalSurface.Frame, _ kind: String, _ index: Int, reference: () throws -> CGImage) async throws {
            let t = CACurrentMediaTime()
            let image = try reference()
            let cpu = (CACurrentMediaTime() - t) * 1000
            let trace = MVGFrameTrace()
            let start = CACurrentMediaTime()
            let hits = window.pageHits, promotions = window.promotions
            let result = try await MVGFrameTrace.$current.withValue(trace) { try await window.display(frame) }
            let elapsed = (CACurrentMediaTime() - start) * 1000
            XCTAssertEqual(result.width, 2064)
            XCTAssertEqual(result.height, 2752)
            let promoted = window.promotions > promotions
            if promoted { XCTAssertEqual(adjacent?.index, index) }
            let work = promoted ? try XCTUnwrap(adjacent?.trace) : trace
            let times = work.milliseconds
            let counters = work.counters
            let hit = window.pageHits > hits
            let reused = window.reusedPixels
            if hit || reused == result.width * result.height {
                XCTAssertEqual(counters.submissions, 0)
                XCTAssertEqual(hit, kind != "scroll")
            } else {
                XCTAssertEqual(counters.submissions, work.overflows.count + 1)
                XCTAssertGreaterThan(times[.gpu] ?? 0, 0)
            }
            let fields = MVGFrameTrace.Stage.allCases.map { "\($0.rawValue)=\(times[$0] ?? 0)" }
            let repeats = work.instanceCounters
            let reuse = work.reuseCounters
            print("Book42 \(name) \(kind) index=\(index) total=\(elapsed) system=\(cpu) " + fields.joined(separator: " ")
                  + " bytes=\(counters.atlasBytes) attempts=\(counters.submissions)"
                  + " positioned=\(repeats.positioned) buffered=\(repeats.buffered) queries=\(repeats.boundsQueries)"
                  + " reused=\(reused) cache=\(hit ? 1 : 0) promoted=\(promoted ? 1 : 0) direct=\(work.directGlyphBatches) compiled=\(reuse.compiled) plans=\(reuse.plans) prepared=\(reuse.prepared) groups=\(reuse.groups)")
            adjacent = nil
            if kind != "scroll" {
                let next = index + (index > previous ? 1 : -1)
                previous = index
                if sheets.indices.contains(next) {
                    let background = MVGFrameTrace()
                    adjacent = (next, background)
                    MVGFrameTrace.$current.withValue(background) { window.prefetch(.page(sheets[next])) }
                    await Task.yield()
                }
            }
            let a = try rgba(image), b = try rgba(result)
            assertFixedPixels(a, b, label: "\(name) \(kind) \(index)")
            #if FIXED_PAGE_QA
            // Export only the dedicated review run, after both render timers have stopped.
            if kind != "first", let capture = reviewCapture {
                try autoreleasepool {
                    try capture.save("\(name)-\(kind)-\(index)", image, result, a, b,
                                     cpu: cpu, elapsed: elapsed, trace: trace)
                }
            }
            #endif
        }
        for (n, i) in [0,1,2,0,1,0,2,1,2,0,2,0,1].enumerated() {
            try await check(.page(sheets[i]), n == 0 ? "first" : "turn", i) { try system.render(sheets[i]) }
        }
        XCTAssertEqual(engine.statistics.readbacks + engine.statistics.sharedImages, 3)
        XCTAssertEqual(window.pageHits + window.promotions, 12)
        XCTAssertLessThanOrEqual(window.cachedBytes, 144 << 20)
        print("BookCache \(name) hits=\(window.pageHits) promotions=\(window.promotions) prefetched=\(window.prefetches) bytes=\(window.cachedBytes) reads=\(engine.statistics.readbacks)")
        for i in [0,1,2,3,2,1,0,3,1,2,1,0] {
            let view = try EBookTextViewportSnapshot(pages: scroll, leadingOffset: CGFloat(i) * 370.25,
                size: size, pixelsPerPoint: 2)
            try await check(.viewport(view), "scroll", i) { try system.render(view) }
        }
        let usage = await engine.usage()
        print("BookLists \(name) \(engine.statistics)")
        print("BookPeak \(name) cpu=\(usage.peakCPUBytes) gpu=\(usage.peakGPUBytes)")
        await window.releaseResources().value
        let drained = await engine.usage()
        XCTAssertEqual(drained.cpuBytes + drained.gpuBytes + drained.inFlight, 0)
    }

    @MainActor
    func testCachedChapterLeafBeforeCapture() async throws {
        let book = try LayoutBook(["First chapter", "Second chapter"].map {
            "<p>" + String(repeating: $0 + " abc 中文. ", count: 80) + "</p>"
        })
        func chapter(_ index: Int) throws -> EBookLayout {
            try EBookLayout(package: book, chapter: book.chapter(at: index),
                configuration: .init(viewport: .init(width: 340, height: 290),
                                     appearance: .init(columns: .single)))
        }
        let a = try chapter(0), b = try chapter(1)
        let first = EBookNativePage(layout: a, index: 0)
        let next = EBookNativePage(layout: b, index: 0)
        let window = EBookMetalSurface()
        func snapshot(_ page: EBookNativePage) throws -> EBookMetalSurface.Frame {
            .page(try XCTUnwrap(EBookTextPageSnapshot(page, pixelsPerPoint: 2)))
        }
        let original = try await window.displayFrame(snapshot(first))
        let generation = window.generation
        var hovered = first
        hovered.linkState.hoveredPath = [0]
        for other in [next, hovered, EBookNativePage(layout: a, index: 1),
                      EBookNativePage(layout: a, index: 0, selection: 1..<3),
                      EBookNativePage(layout: a, index: 0, highlights: [.init(markID: nil, range: 1..<3, color: .blue)]),
                      EBookNativePage(layout: try chapter(0), index: 0)] {
            XCTAssertNil(window.displayCachedPage(other, pixelsPerPoint: 2))
        }
        XCTAssertNil(window.displayCachedPage(first, pixelsPerPoint: 1))
        XCTAssertFalse(window.needsPageCaptureForPrefetch(first, pixelsPerPoint: 2))
        XCTAssertTrue(window.needsPageCaptureForPrefetch(next, pixelsPerPoint: 2))
        XCTAssertEqual(window.generation, generation)
        window.prefetch(try snapshot(next))
        let deadline = ContinuousClock.now + .seconds(5)
        while window.prefetches == 0 && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(window.needsPageCaptureForPrefetch(next, pixelsPerPoint: 2))
        let hit = try XCTUnwrap(window.displayCachedPage(next, pixelsPerPoint: 2))
        XCTAssertFalse(hit === original)
        let reference = try await EBookMetalSurface(pageBudget: 0).displayFrame(snapshot(next))
        XCTAssertEqual(try hit.bgraBytes(), try reference.bgraBytes())
        XCTAssertTrue(window.displayCachedPage(first, pixelsPerPoint: 2) === original)
        XCTAssertEqual(window.pageHits, 2)
        await window.releaseResources().value
        XCTAssertNil(window.displayCachedPage(first, pixelsPerPoint: 2))
    }

    func testPhysicalPageBreakAndRestoredSeam() throws {
        let book = try LayoutBook(["<p>End</p>", """
            <div style="page-break-after:always"></div>
            <h1 style="page-break-before:always">Next</h1>
            <p style="page-break-before:always">Second</p>
            <p style="page-break-before:always">Third</p>
            """, "<p style='break-before:left'>Left</p>"])
        var config = EBookLayout.Configuration(viewport: .init(width: 960, height: 640),
                                               appearance: .init(columns: .double))
        config.independentChapters = true
        config.pairsChapterLeaves = true
        func load(_ index: Int) throws -> EBookLayout {
            try .paginatedSection(package: book, chapter: book.chapter(at: index), configuration: config, imageDimensions: [:])
        }
        let next = try load(1)
        let previous = try load(0)
        let seam = try XCTUnwrap(previous.followingContinuation)
        XCTAssertEqual(next.openingLeaf, seam.frame)
        XCTAssertEqual(next.pages.count, 2)
        XCTAssertEqual(next.pages[1].columns.count, 2)
        XCTAssertEqual(previous.progressPages().leafCount, 2)
        XCTAssertEqual(next.progressPages().leafCount, 3)
        let second = try XCTUnwrap(seam.layout.logicalRange(onPage: 1)?.lowerBound)
        XCTAssertEqual(next.pageIndex(forLogicalOffset: second), 1)
        XCTAssertEqual(next.progressPages().leafIndex(at: second), 1)
        XCTAssertEqual(book.chapterOpenings.opening(for: next.chapter, in: book, configuration: config)?.host, 0)
        XCTAssertNil(try load(2).openingLeaf)
        let sided = try LayoutBook(["<p>End</p>", "<p style='break-before:right'>Begin</p>"])
        let end = try EBookLayout.paginatedSection(package: sided, chapter: sided.chapter(at: 0),
                                                    configuration: config, imageDimensions: [:])
        XCTAssertNil(end.followingContinuation)
    }

    func testIllustrationFitsOnePhysicalLeaf() throws {
        let image = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="1600" height="800"><rect width="1600" height="800"/></svg>"#.utf8)
        let markup = "<div><img src='figure.svg' style='width:100%'/></div>"
        let book = try LayoutBook(["<p>Before</p>", markup, "<p>After</p>"], images: ["figure.svg": image])
        var config = EBookLayout.Configuration(viewport: .init(width: 960, height: 640),
                                               appearance: .init(columns: .double))
        config.independentChapters = true
        config.pairsChapterLeaves = true
        let host = try EBookLayout.paginatedSection(package: book, chapter: book.chapter(at: 0),
                                                    configuration: config, imageDimensions: [:])
        XCTAssertEqual(host.followingIllustrationSection, 1)
        XCTAssertEqual(host.followingIllustrationLeafNumber, 0)
        let continuation = try XCTUnwrap(host.followingContinuation)
        XCTAssertEqual(continuation.layout.chapter.spineIndex, 2)
        let first = host.pages[0]
        XCTAssertEqual(host.positionPageCenters(onPage: 0).count, 2)
        XCTAssertGreaterThan(first.illustrationBounds.minY, try XCTUnwrap(first.columns.first?.lines.last?.bounds.maxY))
        XCTAssertLessThan(first.illustrationBounds.maxX, 480)
        XCTAssertEqual(host.bookmarkLeaves(onPage: 0).first?.section, 0)
        XCTAssertEqual(book.chapterOpenings.illustrationHost(for: 1, configuration: config), 0)
        for span in [false, true] {
            let style = span ? "column-span:all" : "display:block"
            let inline = try LayoutBook(["<p>Before</p><figure style='\(style)'><img src='figure.svg'/></figure><p>After</p>"],
                                        images: ["figure.svg": image])
            let chapter = try inline.chapter(at: 0)
            let sizes = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: inline)
            let layout = try EBookLayout.paginatedSection(package: inline, chapter: chapter,
                                                          configuration: config, imageDimensions: sizes)
            XCTAssertEqual(layout.pages.flatMap(\.spanningImages).count, span ? 1 : 0)
            XCTAssertTrue(layout.pages.allSatisfy { !$0.columns.isEmpty || !$0.spanningImages.isEmpty })
        }
    }

    @MainActor
    func testPairedLeafSnapshotAndTextures() async throws {
        let book = try LayoutBook(["<p>" + String(repeating: "中文正文", count: 350) + "</p>"])
        var config = EBookLayout.Configuration(viewport: .init(width: 640, height: 512),
                                               appearance: .init(columns: .double))
        config.independentChapters = true
        config.pairsChapterLeaves = true
        let body = try EBookLayout.paginatedSection(package: book, chapter: book.chapter(at: 0),
                                                    configuration: config, imageDimensions: [:])
        let native = EBookNativePage(layout: body, index: 0)
        let window = EBookMetalSurface()
        let frame = try XCTUnwrap(window.capturePage(native, pixelsPerPoint: 1.25))
        let first = try await window.displayFrame(frame)
        let hit = try XCTUnwrap(window.displayCachedPage(native, pixelsPerPoint: 1.25))
        XCTAssertEqual(hit.leaves.count, 2)
        XCTAssertTrue(zip(hit.leaves, first.leaves).allSatisfy { $0 === $1 })
        XCTAssertNil(window.displayCachedPage(native, pixelsPerPoint: 2))
        let reference = try await EBookMetalPageRenderer.makeDefault().frame(XCTUnwrap(EBookTextPageSnapshot(native, pixelsPerPoint: 1.25)))
        XCTAssertEqual(try hit.bgraBytes(), try reference.bgraBytes())
        await window.releaseResources().value
        XCTAssertEqual(window.cachedBytes, 0)
        XCTAssertNil(window.displayCachedPage(native, pixelsPerPoint: 1.25))
    }

    @MainActor
    func testIndependentChapterLeaves() async throws {
        let text = "<p>" + String(repeating: "中文正文", count: 350) + "</p>"
        let book = try LayoutBook(["<p>Title</p>", text, "<p>Start</p><p style='page-break-before:always'>End</p>"])
        var settings = EBookLayout.Configuration(viewport: .init(width: 640, height: 512),
                                                  appearance: .init(columns: .double))
        settings.independentChapters = true
        func chapter(_ index: Int) throws -> EBookLayout {
            try EBookLayout.paginatedSection(package: book, chapter: book.chapter(at: index),
                                              configuration: settings, imageDimensions: [:])
        }
        let title = try chapter(0), body = try chapter(1), forced = try chapter(2)
        XCTAssertNil(title.followingContinuation)
        XCTAssertNil(body.openingLeaf)
        XCTAssertEqual(forced.pages.count, 2)
        XCTAssertEqual(title.pages.first?.columns.count, 1)
        let native = EBookNativePage(layout: body, index: 0)
        let pair = try XCTUnwrap(EBookMetalSurface.Frame.paged(native, pixelsPerPoint: 1.25))
        guard case .facing = pair else { return XCTFail("Expected two static snapshots, columns \(body.pages[0].columns.count)") }
        let window = EBookMetalSurface()
        let result = try await window.displayFrame(pair)
        XCTAssertEqual(result.leaves.count, 2)
        XCTAssertEqual(result.leaves.map(\.width), [400, 400])
        let whole = try XCTUnwrap(EBookTextPageSnapshot(native, pixelsPerPoint: 1.25))
        let reference = try await EBookMetalPageRenderer.makeDefault().frame(whole)
        XCTAssertEqual(try result.bgraBytes(), try reference.bgraBytes())
        XCTAssertTrue(window.displayCachedPage(native, pixelsPerPoint: 1.25) === result)
        let marked = EBookNativePage(layout: body, index: 0, selection: 2..<8)
        XCTAssertNil(window.displayCachedPage(marked, pixelsPerPoint: 1.25))
        if case .facing = try EBookMetalSurface.Frame.paged(marked, pixelsPerPoint: 1.25) {
            XCTFail("Selection must keep the complete spread")
        }
        let tiny = EBookMetalSurface(pageBudget: 1)
        _ = try await tiny.displayFrame(pair)
        XCTAssertNil(tiny.displayCachedPage(native, pixelsPerPoint: 1.25))
    }

    @MainActor
    func testFacingFractionalClipRounding() async throws {
        let book = try LayoutBook(["<p>" + String(repeating: "A chapter with flowing text. ", count: 140) + "</p>"])
        var settings = EBookLayout.Configuration(viewport: .init(width: 640, height: 512),
                                                  appearance: .init(columns: .double))
        settings.independentChapters = true
        let layout = try EBookLayout.paginatedSection(package: book, chapter: book.chapter(at: 0),
                                                      configuration: settings, imageDimensions: [:])
        let page = EBookNativePage(layout: layout, index: 0)
        let pair = try XCTUnwrap(EBookMetalSurface.Frame.paged(page, pixelsPerPoint: 2))
        let frame = try await EBookMetalSurface().displayFrame(pair)
        let full = try XCTUnwrap(EBookTextPageSnapshot(page, pixelsPerPoint: 2))
        let expected = try await EBookMetalPageRenderer.makeDefault().frame(full)
        XCTAssertEqual(try frame.bgraBytes(), try expected.bgraBytes())
    }

    @MainActor
    func testLeafReuseAcrossDifferentSpreadPositions() async throws {
        let book = try LayoutBook(["<p>" + String(repeating: "一二三四五六七八九十，正文段落。", count: 250) + "</p>"])
        var config = EBookLayout.Configuration(viewport: .init(width: 640, height: 512),
                                                appearance: .init(columns: .double))
        config.independentChapters = true
        config.pairsChapterLeaves = true
        let layout = try EBookLayout.paginatedSection(package: book, chapter: book.chapter(at: 0),
                                                       configuration: config, imageDimensions: [:])
        let window = EBookMetalSurface()
        let first = EBookNativePage(layout: layout, index: 0)
        let next = EBookNativePage(layout: layout, index: 1)
        typealias Leaf = EBookMetalSurface.PhysicalPage
        let b = try XCTUnwrap(Leaf(first, column: 1))
        let c = try XCTUnwrap(Leaf(next, column: 0))
        let d = try XCTUnwrap(Leaf(next, column: 1))
        let ab = try await window.displayFrame(XCTUnwrap(window.capturePage(first, pixelsPerPoint: 2)))
        guard ab.leaves.count == 2 else { return XCTFail("Expected two independent page textures") }
        XCTAssertNil(window.displayCachedFacing(left: b, right: c, pixelsPerPoint: 2))
        let bc = try await window.displayFrame(XCTUnwrap(window.captureFacing(left: b, right: c, pixelsPerPoint: 2)))
        guard bc.leaves.count == 2 else { return XCTFail("Expected a recomposed spread") }
        XCTAssertTrue(bc.leaves[0] === ab.leaves[1])
        let bytes = window.cachedBytes
        let cb = try XCTUnwrap(window.displayCachedFacing(left: c, right: b, pixelsPerPoint: 2))
        XCTAssertTrue(cb.leaves[0] === bc.leaves[1])
        XCTAssertTrue(cb.leaves[1] === ab.leaves[1])
        XCTAssertEqual(bytes, window.cachedBytes)
        let cd = try await window.displayFrame(XCTUnwrap(window.capturePage(next, pixelsPerPoint: 2)))
        let bd = try XCTUnwrap(window.displayCachedFacing(left: b, right: d, pixelsPerPoint: 2))
        XCTAssertTrue(bd.leaves[1] === cd.leaves.last)
        let renderer = try EBookMetalPageRenderer.makeDefault()
        let whole = try await renderer.frame(XCTUnwrap(EBookTextPageSnapshot(next, pixelsPerPoint: 2)))
        let original = try await renderer.frame(XCTUnwrap(EBookTextPageSnapshot(first, pixelsPerPoint: 2)))
        XCTAssertEqual(try ab.bgraBytes() as Data, try original.bgraBytes() as Data)
        let pixels = try whole.bgraBytes() as Data
        let bPixels = try ab.leaves[1].bgraBytes() as Data
        var expected = Data()
        for y in 0..<whole.height {
            let start = y * whole.bytesPerRow
            expected.append(contentsOf: bPixels[(start / 2)..<(start / 2 + whole.width * 2)])
            expected.append(contentsOf: pixels[start..<(start + whole.width * 2)])
        }
        XCTAssertEqual(try bc.bgraBytes() as Data, expected)
        XCTAssertNil(window.displayCachedFacing(left: b, right: c, pixelsPerPoint: 1))
        let marked = try XCTUnwrap(Leaf(EBookNativePage(layout: layout, index: 0, selection: 1..<4), column: 1))
        XCTAssertNil(window.displayCachedFacing(left: marked, right: c, pixelsPerPoint: 2))
        XCTAssertNil(try window.captureFacing(left: marked, right: c, pixelsPerPoint: 2))
        await window.releaseResources().value
        XCTAssertNil(window.displayCachedFacing(left: b, right: c, pixelsPerPoint: 2))
    }

    @MainActor
    func testLeafReuseAtChapterSeam() async throws {
        let book = try LayoutBook(["<p>章末</p>", "<p>新章</p><p style='break-before:page'>第二页</p>"])
        var config = EBookLayout.Configuration(viewport: .init(width: 960, height: 640),
                                                appearance: .init(columns: .double))
        config.independentChapters = true
        config.pairsChapterLeaves = true
        let host = try EBookLayout.paginatedSection(package: book, chapter: book.chapter(at: 0),
                                                     configuration: config, imageDimensions: [:])
        let seam = try XCTUnwrap(host.followingContinuation)
        let first = EBookNativePage(layout: host, index: 0)
        let second = EBookNativePage(layout: seam.layout, index: 0)
        let window = EBookMetalSurface()
        let captured = try XCTUnwrap(window.capturePage(first, following: second, pixelsPerPoint: 2))
        let result = try await window.displayFrame(captured)
        guard result.leaves.count == 2 else { return XCTFail("Expected two chapter textures") }
        let oracle = try XCTUnwrap(EBookTextSpreadSnapshot(leading: first, following: second, pixelsPerPoint: 2))
        let reference = try await EBookMetalPageRenderer.makeDefault().frame(oracle)
        XCTAssertEqual(try result.bgraBytes() as Data, try reference.bgraBytes() as Data)
        let hit = try XCTUnwrap(window.displayCachedPage(first, following: second, pixelsPerPoint: 2))
        XCTAssertTrue(hit.leaves.first === result.leaves.first)
        XCTAssertTrue(hit.leaves.last === result.leaves.last)
        let left = try XCTUnwrap(EBookMetalSurface.PhysicalPage(first, column: 0))
        let right = try XCTUnwrap(EBookMetalSurface.PhysicalPage(second, column: 0))
        let reversed = try XCTUnwrap(window.displayCachedFacing(left: right, right: left, pixelsPerPoint: 2))
        XCTAssertTrue(reversed.leaves.first === result.leaves.last)
        let marked = EBookNativePage(layout: seam.layout, index: 0, selection: 0..<1)
        XCTAssertNil(window.displayCachedPage(first, following: marked, pixelsPerPoint: 2))
    }

    func testChineseHeadingRealChapterPagination() throws {
        guard let root = ProcessInfo.processInfo.environment["EBOOK_REAL_PROFILE_DIR"] else {
            throw XCTSkip("Supply the Chinese EPUB in EBOOK_REAL_PROFILE_DIR")
        }
        let url = URL(fileURLWithPath: root).appendingPathComponent("Chinese.epub")
        let book = FileLayoutBook(source: .archive(try Archive(file: url)), paths: ["OEBPS/Text/part0011.xhtml"])
        let chapter = try book.chapter(at: 0)
        let title = try XCTUnwrap(chapter.elements.first { $0.name == "h1" })
        let body = try XCTUnwrap(chapter.elements.first { $0.name == "p" })
        for width in [390.0, 768.0] {
            let layout = try EBookLayout(package: book, chapter: chapter,
                configuration: .init(viewport: .init(width: width, height: 900), appearance: .init(columns: .single)))
            let column = try XCTUnwrap(layout.pages.first?.columns.first)
            let headings = layout.selectionRects(for: title.range, onPage: 0)
            let firstBody = try XCTUnwrap(layout.selectionRects(for: body.range, onPage: 0).first)
            XCTAssertFalse(headings.isEmpty)
            if width == 390 { XCTAssertGreaterThan(headings.count, 1) }
            for box in headings {
                XCTAssertGreaterThanOrEqual(box.minX, column.bounds.minX - 1)
                XCTAssertLessThanOrEqual(box.maxX, column.bounds.maxX + 1)
                XCTAssertLessThanOrEqual(box.maxY, firstBody.minY + 1)
            }
            let border = try XCTUnwrap(layout.flowBoxFragments(onPage: 0).first)
            XCTAssertNotNil(border.borders[.bottom])
            XCTAssertLessThanOrEqual(border.rect.maxY, firstBody.minY + 1)
            for (a, b) in zip(layout.pages, layout.pages.dropFirst()) {
                XCTAssertEqual(a.layoutRange.upperBound, b.layoutRange.lowerBound)
            }
        }
    }

    func testFlowCSSParagraphMarginsAndPagination() throws {
        func gap(_ styles: String) throws -> Double {
            let book = try LayoutBook(["<style>p {margin:0} \(styles)</style><p>第一段</p><p>第二段</p>"])
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                configuration: .init(viewport: .init(width: 450, height: 720), appearance: .init()))
            let lines = try XCTUnwrap(layout.pages.first?.columns.first).lines
            XCTAssertEqual(lines.count, 2)
            return try XCTUnwrap(lines.last).baseline.y - XCTUnwrap(lines.first).baseline.y
        }
        let plain = try gap("")
        XCTAssertEqual(try gap("p { margin:14px 0 10px }") - plain, 14, accuracy: 0.01)
        XCTAssertEqual(try gap("p { margin-bottom:18px }") - plain, 18, accuracy: 0.01)
        let book = try LayoutBook(["<h2 style='page-break-after:always'>第一章</h2><p style='break-before:page'>正文</p>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 450, height: 720), appearance: .init(columns: .single)))
        XCTAssertEqual(layout.pages.count, 2)
    }

    func testOrderedFlowListsAndLogicalSpacing() throws {
        let book = try LayoutBook(["""
            <ol start="9" style="padding-inline-start:20px"><li>甲</li><li>乙</li><li value="15">丙</li><li>丁</li></ol>
            <ol reversed="reversed"><li>戊</li><li>己</li></ol>
            <ul style="list-style:none"><li>庚</li></ul>
            <p style="margin-block:12px 19px">尾</p>
            """])
        let chapter = try book.chapter(at: 0)
        let type = try EBookTypography(chapter: chapter, stylesheet: EBookCSS(chapter: chapter, publication: book),
                                       appearance: .init(), publication: book)
        let items = chapter.elements.filter { $0.name == "li" }
        XCTAssertEqual(items.map { type.listMarkers[$0.path] }, ["9.", "10.", "15.", "16.", "2.", "1.", nil])
        let end = try XCTUnwrap(chapter.elements.last { $0.name == "p" })
        let paragraph = try XCTUnwrap(type.attributed.attribute(.ebookHBParagraph, at: end.range.lowerBound,
                                                                 effectiveRange: nil) as? EBookHBParagraph)
        XCTAssertEqual(paragraph.style.spacingAfter, 19)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 450, height: 720), appearance: .init()))
        let bounds = try XCTUnwrap(layout.pages.first?.columns.first).bounds
        let item = try XCTUnwrap(items.first)
        let rect = try XCTUnwrap(layout.selectionRects(for: item.range, onPage: 0).first)
        XCTAssertGreaterThan(rect.minX, bounds.minX + 20)
        for entry in items.prefix(4) {
            let first = try XCTUnwrap(layout.selectionRects(for: entry.range, onPage: 0).first)
            XCTAssertEqual(first.minX, rect.minX, accuracy: 0.01)
        }
        XCTAssertFalse(chapter.text.string.contains("9."))
    }

    func testReflowHeadingLeading() throws {
        func distance(_ rule: String) throws -> Double {
            let book = try LayoutBook(["<div style='font-size:16px;line-height:1.618em'><h1 style='font-size:2.5em;white-space:pre;\(rule)'>第三章\n的奇迹吗</h1></div>"])
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                configuration: .init(viewport: .init(width: 450, height: 720), appearance: .init()))
            let lines = try XCTUnwrap(layout.pages.first?.columns.first).lines
            guard lines.count >= 2 else { throw CocoaError(.fileReadCorruptFile) }
            return lines[1].baseline.y - lines[0].baseline.y
        }
        XCTAssertGreaterThanOrEqual(try distance(""), 40)
        // Baseline spacing can also include glyph extents. Check the
        // authored line box before the typesetter positions either line.
        let explicit = try LayoutBook(["<h1 style='font-size:40px;line-height:32px'>标题</h1>"])
        let chapter = try explicit.chapter(at: 0)
        let type = try EBookTypography(chapter: chapter, stylesheet: EBookCSS(chapter: chapter, publication: explicit),
                                       appearance: .init(), publication: explicit)
        XCTAssertEqual(type.attributed.attribute(.ebookLineHeight, at: 0, effectiveRange: nil) as? HBLineHeight, .points(32))
        let bordered = try LayoutBook(["<h1 style='border-bottom:2px dashed #c7c7c7'>章节标题</h1><p>正文</p>"])
        let layout = try EBookLayout(package: bordered, chapter: bordered.chapter(at: 0),
            configuration: .init(viewport: .init(width: 450, height: 720), appearance: .init()))
        let box = try XCTUnwrap(layout.flowBoxFragments(onPage: 0).first)
        XCTAssertNotNil(box.borders[.bottom])
        XCTAssertFalse(box.borderPaints.isEmpty)
    }

    @MainActor
    func testBookPageCache() async throws {
        let engine = try EBookMetalPageRenderer.makeDefault()
        let window = EBookMetalSurface(renderer: engine)
        let system = SystemPageRenderer()
        let book = try LayoutBook(["<p>" + String(repeating: "Wind and water. ", count: 240) + "</p>"])
        func layout(paper: Bool) throws -> EBookLayout {
            var appearance = LayoutAppearance(columns: .single)
            appearance.theme = paper ? .paper : .light
            return try EBookLayout(package: book, chapter: book.chapter(at: 0),
                configuration: .init(viewport: .init(width: 340, height: 290), appearance: appearance))
        }
        let day = try layout(paper: false), paper = try layout(paper: true)
        func page(_ layout: EBookLayout, _ index: Int, scale: CGFloat = 2,
                  selection: Range<Int>? = nil) throws -> EBookTextPageSnapshot {
            try XCTUnwrap(EBookTextPageSnapshot(.init(layout: layout, index: index, selection: selection),
                                                 pixelsPerPoint: scale))
        }
        func check(_ snapshot: EBookTextPageSnapshot, hit: Bool) async throws {
            // A single miss can read back multiple bands on the simulator.
            let hits = window.pageHits
            let output = try await window.display(.page(snapshot))
            XCTAssertEqual(window.pageHits, hits + (hit ? 1 : 0))
            assertFixedPixels(try rgba(system.render(snapshot)), try rgba(output), label: "cache")
        }
        try await check(page(day, 0), hit: false)
        let token = window.generation
        window.prefetch(.page(try page(day, 1)))
        let deadline = ContinuousClock.now + .seconds(5)
        while window.prefetches == 0 && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(window.prefetches, 1)
        XCTAssertEqual(window.generation, token)
        for index in [1, 0, 1, 0] { try await check(page(day, index), hit: true) }
        try await check(page(day, 0, selection: 0..<3), hit: false)
        try await check(page(day, 0, scale: 1), hit: false)
        try await check(page(paper, 0), hit: false)
        try await check(page(day, 0), hit: true)
        try await check(page(day, 1), hit: false) // evicted by the third distinct variant
        let stale = try page(day, 2)
        window.prefetch(.page(stale))
        window.invalidate()
        try await check(page(day, 1), hit: true)
        try await check(stale, hit: false)
        window.prefetch(.page(try page(day, 3)))
        await window.releaseResources().value
        XCTAssertEqual(window.cachedBytes, 0)
        let usage = await engine.usage()
        XCTAssertEqual(usage.gpuBytes + usage.cpuBytes + usage.inFlight, 0)
    }

    @MainActor
    func testMetalNeighborReversal() async throws {
        let engine = try EBookMetalPageRenderer.makeDefault()
        let book = try LayoutBook(["<p>" + String(repeating: "Wind and water. ", count: 240) + "</p>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 340, height: 290),
                                 appearance: .init(columns: .single)))
        let pages = try (0...4).map { index in
            try XCTUnwrap(EBookTextPageSnapshot(.init(layout: layout, index: index), pixelsPerPoint: 2))
        }
        let window = EBookMetalSurface(renderer: engine)
        func warm(_ window: EBookMetalSurface, _ index: Int) async {
            let count = window.prefetches
            window.prefetch(.page(pages[index]))
            let deadline = ContinuousClock.now + .seconds(5)
            while window.prefetches == count && ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertEqual(window.prefetches, count + 1)
        }
        _ = try await window.displayFrame(.page(pages[1]))
        await warm(window, 2)
        _ = try await window.displayFrame(.page(pages[2]))
        await warm(window, 3)
        _ = try await window.displayFrame(.page(pages[1]))
        await warm(window, 0)
        let full = window.cachedBytes
        let hits = window.pageHits
        for index in [2, 1, 2, 1, 2] {
            _ = try await window.displayFrame(.page(pages[index]))
            window.prefetch(.page(pages[index == 2 ? 3 : 0]))
        }
        _ = try await window.displayFrame(.page(pages[3]))
        XCTAssertEqual(window.pageHits, hits + 6)
        XCTAssertEqual(window.promotions, 0)
        XCTAssertEqual(window.prefetches, 3)
        await warm(window, 4)
        XCTAssertLessThan(window.cachedBytes, full)
        await window.releaseResources().value
        XCTAssertEqual(window.cachedBytes, 0)

        // The extra neighbor must still fit the original byte budget.
        let tight = EBookMetalSurface(renderer: engine, pageBudget: full - 1)
        _ = try await tight.displayFrame(.page(pages[1]))
        await warm(tight, 2)
        _ = try await tight.displayFrame(.page(pages[2]))
        await warm(tight, 3)
        _ = try await tight.displayFrame(.page(pages[1]))
        await warm(tight, 0)
        XCTAssertLessThan(tight.cachedBytes, full)
        let previousHits = tight.pageHits
        _ = try await tight.displayFrame(.page(pages[1]))
        XCTAssertEqual(tight.pageHits, previousHits + 1)
        await tight.releaseResources().value
        let usage = await engine.usage()
        XCTAssertEqual(usage.gpuBytes + usage.cpuBytes + usage.inFlight, 0)
    }

    @MainActor
    func testRenderWindowLifetime() async throws {
        try await exerciseWindow(profile: false)
    }

    @MainActor
    func testRenderWindowProfile() async throws {
        try await exerciseWindow(profile: true)
    }

    @MainActor
    private func exerciseWindow(profile: Bool) async throws {
        let system = SystemPageRenderer()
        let engine = try EBookMetalPageRenderer.makeDefault()
        // Keep the original per-submission benchmark independent of the page cache.
        let window = EBookMetalSurface(renderer: engine, pageBudget: 0)
        let size = CGSize(width: 340, height: 290)
        func pages(_ name: String, scrolling: Bool) throws -> [EBookTextPageSnapshot] {
            let book = try LayoutBook(["<p>" + String(repeating: name + " harbor, sea and sky. ", count: 100) + "</p>"])
            var appearance = LayoutAppearance(columns: .single)
            if scrolling { appearance.flow = .scrolled }
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                                         configuration: .init(viewport: size.bookSize, appearance: appearance))
            XCTAssertGreaterThan(layout.pages.count, 2)
            return try [0, 1, 2, 0].enumerated().map { n, index in
                let input = EBookNativePage(layout: layout, index: index, selection: n == 3 ? 0..<3 : nil)
                return try XCTUnwrap(scrolling ? EBookTextPageSnapshot(continuous: input, pixelsPerPoint: 2)
                                               : EBookTextPageSnapshot(input, pixelsPerPoint: 2))
            }
        }
        let sheets = try pages("North", scrolling: false)
        let scroll = try pages("South", scrolling: true)
        func timed(_ operation: () async throws -> CGImage) async throws -> (CGImage, Double) {
            let start = CACurrentMediaTime()
            let image = try await operation()
            return (image, (CACurrentMediaTime() - start) * 1000)
        }
        var reused = Set<String>()
        func metal(_ frame: EBookMetalSurface.Frame, _ kind: String, _ systemMS: Double) async throws -> (CGImage, Double) {
            guard profile else { return try await timed { try await window.display(frame) } }
            let trace = MVGFrameTrace()
            let result = try await MVGFrameTrace.$current.withValue(trace) {
                try await timed { try await window.display(frame) }
            }
            let values = trace.milliseconds
            let counters = trace.counters
            XCTAssertEqual(counters.submissions, 1 + trace.overflows.count)
            XCTAssertTrue(trace.overflows.isEmpty, "Unexpected scratch retry in the reference viewport")
            XCTAssertGreaterThanOrEqual(values[.wait] ?? 0, values[.gpu] ?? 0)
            XCTAssertGreaterThan(values[.gpu] ?? 0, 0, "GPU timestamps unavailable")
            if kind == "first" { XCTAssertGreaterThan(trace.computedGlyphs, 0) }
            if counters.atlasBytes == 0 && trace.computedGlyphs == 0 { reused.insert(kind) }
            let instances = trace.instanceCounters
            XCTAssertGreaterThan(counters.hits + counters.misses + instances.positioned, 0)
            let fields = MVGFrameTrace.Stage.allCases.map { "\($0.rawValue)=\(values[$0] ?? 0)" }
            print("EBook40 \(kind) system=\(systemMS) total=\(result.1) " + fields.joined(separator: " ")
                  + " hits=\(counters.hits) misses=\(counters.misses) bytes=\(counters.atlasBytes)"
                  + " positioned=\(instances.positioned) buffered=\(instances.buffered) queries=\(instances.boundsQueries)"
                  + " attempts=\(counters.submissions) discarded=\(trace.discardedGPUTimeMS) masks=\(trace.overflows)")
            return result
        }
        func summarize(_ label: String, _ values: [Double]) {
            let sorted = values.sorted()
            print("EBook timing \(label) n=\(values.count) medianMs=\(sorted[sorted.count / 2]) p95Ms=\(sorted[Int(Double(sorted.count - 1) * 0.95)])")
        }
        var turns = [Double](), cpuTurns = [Double](), moves = [Double](), cpuMoves = [Double]()
        for (i, index) in [0,1,2,3,1,0,2,1,2,0,3,0,1].enumerated() {
            let page = sheets[index]
            let (reference, cpu) = try await timed { try system.render(page) }
            let (output, gpu) = try await metal(.page(page), i == 0 ? "first" : "turn", cpu)
            assertFixedPixels(try rgba(reference), try rgba(output), label: "turn \(i)")
            if i == 0 { print("EBook cold frame systemMs=\(cpu) metalMs=\(gpu)") }
            else { turns.append(gpu); cpuTurns.append(cpu) }
            if i == 3 { XCTAssertEqual(engine.statistics.hits, 1) }
        }
        for i in [0,1,2,3,2,1,0,3,1,2,1,0] {
            let viewport = try EBookTextViewportSnapshot(pages: Array(scroll.prefix(3)),
                leadingOffset: CGFloat(i) * 80.5, size: size, pixelsPerPoint: 2)
            let (reference, cpu) = try await timed { try system.render(viewport) }
            let (output, gpu) = try await metal(.viewport(viewport), "scroll", cpu)
            assertFixedPixels(try rgba(reference), try rgba(output), label: "reverse \(i)")
            moves.append(gpu); cpuMoves.append(cpu)
        }
        if profile { XCTAssertEqual(reused, ["turn", "scroll"]) }
        summarize("turn system", cpuTurns)
        summarize("turn metal", turns)
        summarize("scroll system", cpuMoves)
        summarize("scroll metal", moves)
        let stats = engine.statistics
        let usage = await engine.usage()
        print("EBook lists \(stats) peakGPU=\(usage.peakGPUBytes) peakCPU=\(usage.peakCPUBytes)")
        XCTAssertGreaterThan(stats.hits, 10)
        XCTAssertEqual(stats.readbacks + stats.sharedImages, 25)
        XCTAssertLessThanOrEqual(stats.peakBytes, 8 << 20)

        let token = window.generation
        let pending = Task { try await window.display(.page(sheets[1])) }
        let startDeadline = ContinuousClock.now + .seconds(5)
        while window.generation == token && ContinuousClock.now < startDeadline { await Task.yield() }
        XCTAssertNotEqual(window.generation, token)
        window.invalidate()
        do { _ = try await pending.value; XCTFail("Published stale page") } catch is CancellationError {}
        let hits = engine.statistics.hits
        window.prefetch(.page(sheets[2]))
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.statistics.hits == hits && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertGreaterThan(engine.statistics.hits, hits, "Prefetch must reach the renderer before pressure")
        let drained = window.releaseResources()
        let reopened = try pages("North", scrolling: false)[0]
        let fresh = try await window.display(.page(reopened))
        await drained.value
        XCTAssertEqual(engine.statistics.bytes, 0)
        let after = await engine.usage()
        print("EBook after trim cpu=\(after.cpuBytes) gpu=\(after.gpuBytes) inFlight=\(after.inFlight)")
        XCTAssertEqual(after.inFlight, 0)
        XCTAssertEqual(after.gpuBytes, 0)
        XCTAssertEqual(after.cpuBytes, 0)
        guard case .mvg = window.path else { return XCTFail("Old cleanup interfered with reopened reader") }
        assertFixedPixels(try rgba(system.render(reopened)), try rgba(fresh), label: "reopened")
        let uncached = EBookMetalPageRenderer(renderer: try MVGRenderer(), listBudget: 1)
        _ = try await uncached.render(reopened)
        XCTAssertEqual(uncached.statistics.bytes, 0)
        await window.releaseResources().value
    }

    @MainActor
    func testCalloutSnapshotOriginalBook() async throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_EFFORTLESS_ENGLISH_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_EFFORTLESS_ENGLISH_FIXTURE to the original EPUB")
        }
        let book = FileLayoutBook(source: .archive(try Archive(file: URL(fileURLWithPath: path))),
                                  paths: ["text/part0002.html"])
        let chapter = try book.chapter(at: 0)
        let dimensions = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        for theme in [LayoutAppearance.Theme.paper, .light] {
            let layout = try EBookLayout(package: book, chapter: chapter, configuration: .init(
                viewport: .init(width: 440, height: 420),
                appearance: .init(theme: theme, columns: .single)), imageDimensions: dimensions)
            let pages = layout.pages.indices.filter { !layout.flowBoxFragments(onPage: $0).isEmpty }
            XCTAssertGreaterThan(pages.count, 2)
            for index in pages {
                let box = try XCTUnwrap(layout.flowBoxFragments(onPage: index).first)
                let range = try XCTUnwrap(layout.logicalRange(onPage: index))
                let word = try XCTUnwrap(range.first { offset in
                    !layout.selectionRects(for: offset..<(offset + 1), onPage: index).isEmpty
                })
                try await checkVerticalInlinePage(layout: layout, frames: [box.rect].map(\.platformRect), selection: word..<(word + 1),
                    spoken: word..<(word + 1), label: "original \(theme) HB \(index)", index: index)
            }
        }
    }

    @MainActor
    func testSpanningCaptionContinuationSnapshots() async throws {
        let image = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="240" height="80"><rect width="240" height="80" fill="navy"/></svg>"#.utf8)
        let caption = String(repeating: "The ferry crossed the broad river. ", count: 34)
        let book = try LayoutBook(["<figure style='column-span:all'><img src='art.svg'/><figcaption>\(caption)Anchor</figcaption></figure><p>Afterward</p>"], images: ["art.svg": image])
        let chapter = try book.chapter(at: 0)
        let end = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "Anchor")))
        let layout = try EBookLayout(package: book, chapter: chapter, configuration: .init(
            viewport: .init(width: 640, height: 290), appearance: .init(columns: .double)))
        let last = try XCTUnwrap(layout.pageIndex(forLogicalOffset: end.lowerBound))
        XCTAssertGreaterThan(last, 0)
        XCTAssertEqual(layout.pages.flatMap(\.spanningImages).count, 1)
        let system = SystemPageRenderer()
        let metal = try EBookMetalPageRenderer.makeDefault()
        for index in 0...last {
            let input = EBookNativePage(layout: layout, index: index, selection: end)
            let snapshot = try XCTUnwrap(EBookTextPageSnapshot(input))
            XCTAssertEqual(snapshot.selectionRects.isEmpty, index != last)
            let cpu = try system.render(snapshot)
            let gpu = try await metal.render(snapshot)
            let native = try rgba(cpu.width, cpu.height) { canvas in
                canvas.setShouldSmoothFonts(false)
                canvas.translateBy(x: 0, y: CGFloat(cpu.height))
                canvas.scaleBy(x: 1, y: -1)
                system.draw(input, in: canvas)
            }
            assertFixedPixels(native, try rgba(cpu), label: "caption \(index) native")
            assertFixedPixels(try rgba(cpu), try rgba(gpu), label: "caption \(index) Metal")
        }
    }

    @MainActor
    func testFixedPanelZoomRestore() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "static-svg", withExtension: "epub", subdirectory: "Fixtures"))
        let source = try FileLayoutBook(source: .archive(Archive(file: url)), paths: ["page.svg"],
                                        fixed: CGSize(width: 120, height: 80))
        let size = CGSize(width: 120, height: 80)
        let chapter = try source.chapter(at: 0)
        let anchor = CGPoint(x: 37, y: 33)
        let screen = CGPoint(x: 60, y: 40)
        let normal = try fixedFixture("static-svg", page: "page.svg")
        let point = try XCTUnwrap(normal.imagePoint(at: anchor.bookPoint, onPage: 0))
        let renderer = try EBookMetalPageRenderer.makeDefault()
        let system = SystemPageRenderer()
        for zoom: CGFloat in [3, 5, 3] {
            let layout = try EBookLayout(package: source, chapter: chapter, configuration: .init(
                viewport: size.bookSize, appearance: .init(), fixedScale: zoom))
            let pan = try XCTUnwrap(layout.imagePanOffset(for: point, onPage: 0, viewport: size.bookSize, at: screen.bookPoint))
            let sheet = try XCTUnwrap(EBookFixedPageSnapshot(.init(layout: layout, index: 0)))
            let frame = try EBookFixedViewportSnapshot(placements: [.init(page: sheet, origin: .zero)],
                viewport: CGRect(origin: pan.platformPoint, size: size), pixelsPerPoint: 2)
            let hit = try XCTUnwrap(frame.locate(screen))
            let restored = try XCTUnwrap(layout.imagePoint(at: hit.pagePoint.bookPoint, onPage: 0))
            XCTAssertEqual(restored.x, point.x, accuracy: 0.00001)
            XCTAssertEqual(restored.y, point.y, accuracy: 0.00001)
            XCTAssertEqual(sheet.link(at: hit.pagePoint), normal.graphicalLink(at: anchor.bookPoint, onPage: 0))
            let output = try await renderer.render(frame)
            assertFixedPixels(try rgba(system.render(frame)), try rgba(output), label: "panel zoom \(zoom)")
        }
    }

    @MainActor
    func testHorizontalRubySnapshots() async throws {
        try await checkRubySnapshots(directions: ["horizontal-tb"])
    }

    @MainActor
    private func checkVerticalRubySnapshots() async throws {
        try await checkRubySnapshots(directions: ["vertical-rl", "vertical-lr"])
    }

    @MainActor
    private func checkRubySnapshots(directions: [String]) async throws {
        for direction in directions {
            let horizontal = direction == "horizontal-tb"
            let markup = """
            <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="ja"><body style="writing-mode: \(direction)">
            <p>朝の<ruby>東京<rt>とうきょう</rt></ruby>を歩く。</p>
            <p>夜の<ruby>東京<rt>とうきょう</rt></ruby>を望む。</p>
            <p>次の<ruby>駅<rt>えき</rt></ruby>に着く。</p></body></html>
            """
            let book = try LayoutBook([markup], standalone: true)
            let chapter = try book.chapter(at: 0)
            let layout = try EBookLayout(package: book, chapter: chapter,
                configuration: .init(viewport: .init(width: 280, height: 320), appearance: .init(columns: .single)))
            XCTAssertTrue(layout.pages.flatMap(\.columns).flatMap(\.lines).allSatisfy { $0.textBackend == .harfBuzz })
            XCTAssertEqual(layout.writingMode, horizontal ? .horizontal : (direction == "vertical-rl" ? .verticalRightToLeft : .verticalLeftToRight))
            XCTAssertEqual(layout.pages.count, 1)
            let readings = chapter.rubyReadings
            XCTAssertEqual(readings.count, 3)
            let first = try XCTUnwrap(readings.first)
            let second = try XCTUnwrap(readings.dropFirst().first)
            let selection = first.base.lowerBound..<second.base.upperBound
            let match = EBookChapter.RubySearchMatch(path: second.path, base: second.base, range: 2..<5)
            let partial = try XCTUnwrap(layout.rubySearchRects(for: match, onPage: 0).first)
            var frames = [CGRect]()
            for reading in readings {
                let whole = EBookChapter.RubySearchMatch(path: reading.path, base: reading.base, range: 0..<reading.text.length)
                let frame = try XCTUnwrap(layout.rubySearchRects(for: whole, onPage: 0).first)
                let base = try XCTUnwrap(layout.selectionRects(for: reading.base, onPage: 0).first)
                if horizontal {
                    XCTAssertLessThan(frame.midY, base.midY)
                    XCTAssertEqual(frame.midX, base.midX, accuracy: 1)
                } else {
                    XCTAssertGreaterThan(frame.midX, base.midX)
                    XCTAssertEqual(frame.midY, base.midY, accuracy: 1)
                }
                let hit = try XCTUnwrap(layout.hit(at: .init(x: frame.midX, y: frame.midY), onPage: 0))
                XCTAssertTrue(hit.isRuby)
                XCTAssertTrue(hit.source.path.starts(with: reading.path))
                XCTAssertEqual(hit.logicalOffset, reading.base.lowerBound)
                frames.append(frame.platformRect)
            }
            if horizontal { XCTAssertLessThan(frames[0].midY, frames[1].midY) }
            else { XCTAssertEqual(frames[0].midX > frames[1].midX, direction == "vertical-rl") }
            XCTAssertTrue(frames[1].insetBy(dx: -0.01, dy: -0.01).contains(partial.platformRect))
            if horizontal { XCTAssertLessThan(partial.width, frames[1].width) }
            else { XCTAssertLessThan(partial.height, frames[1].height) }
            try await checkVerticalInlinePage(layout: layout, frames: frames, selection: selection,
                                              spoken: second.base, label: "ruby \(direction)", match: match)
        }
    }

    @MainActor
    func testHBVerticalCombinedTextSnapshots() async throws {
        try await checkVerticalCombinedTextSnapshots()
    }

    @MainActor
    private func checkVerticalCombinedTextSnapshots() async throws {
        for direction in ["vertical-rl", "vertical-lr"] {
            let markup = """
            <html xmlns="http://www.w3.org/1999/xhtml"><body style="writing-mode: \(direction); font-size: 30px">
            <p>第<span id="pair" style="text-combine-upright: all">12</span>回。</p>
            <p>西暦<span id="year" style="text-combine-upright: digits 4">1842</span>年。</p>
            <p>組<span id="letters" style="-epub-text-combine: horizontal">AB</span>班。</p>
            <p><ruby>組<rt>くみ</rt></ruby>は<span id="lower" style="text-combine-upright: all">gy</span>。</p>
            </body></html>
            """
            let book = try LayoutBook([markup], standalone: true)
            let chapter = try book.chapter(at: 0)
            let layout = try EBookLayout(package: book, chapter: chapter,
                configuration: .init(viewport: .init(width: 440, height: 340), appearance: .init(columns: .single)))
            XCTAssertTrue(layout.pages.flatMap(\.columns).flatMap(\.lines).allSatisfy { $0.textBackend == .harfBuzz })
            XCTAssertEqual(layout.writingMode, direction == "vertical-rl" ? .verticalRightToLeft : .verticalLeftToRight)
            XCTAssertEqual(layout.pages.count, 1)
            XCTAssertEqual(layout.visibleText(onPage: 0), chapter.text.string)
            let pair = try XCTUnwrap(chapter.element(withFragment: "pair")?.range)
            let year = try XCTUnwrap(chapter.element(withFragment: "year")?.range)
            let letters = try XCTUnwrap(chapter.element(withFragment: "letters")?.range)
            var frames = [CGRect]()
            let lower = try XCTUnwrap(chapter.element(withFragment: "lower")?.range)
            for group in [pair, year, letters, lower] {
                let cell = try XCTUnwrap(layout.selectionRects(for: group, onPage: 0).first)
                XCTAssertEqual(cell.width, 30, accuracy: 0.1)
                XCTAssertEqual(cell.height, cell.width, accuracy: 0.1)
                if let previous = frames.last {
                    XCTAssertEqual(previous.midX > cell.midX, direction == "vertical-rl")
                }
                frames.append(cell.platformRect)
                var lastEdge: CGFloat?
                for offset in group {
                    let part = try XCTUnwrap(layout.selectionRects(for: offset..<(offset + 1), onPage: 0).first)
                    XCTAssertGreaterThan(part.width, 0)
                    XCTAssertTrue(cell.insetBy(dx: -0.1, dy: -0.1).contains(part))
                    if let lastEdge {
                        XCTAssertEqual(part.minX, lastEdge, accuracy: 0.1)
                        let caret = try XCTUnwrap(layout.selectionCaret(at: offset, edge: .start, onPage: 0))
                        XCTAssertEqual(caret.bar.midX, lastEdge, accuracy: 0.1)
                        XCTAssertGreaterThan(caret.bar.height, caret.bar.width)
                        let hit = try XCTUnwrap(layout.hit(at: .init(x: lastEdge, y: cell.midY), onPage: 0))
                        XCTAssertEqual(hit.logicalOffset, offset)
                    }
                    lastEdge = part.maxX
                }
            }
            let selection = (pair.lowerBound + 1)..<(year.upperBound - 1)
            let spoken = (year.lowerBound + 1)..<(year.lowerBound + 2)
            try await checkVerticalInlinePage(layout: layout, frames: frames, selection: selection,
                                              spoken: spoken, label: "tcy \(direction)")
        }
    }

    private func mixedLayout(_ direction: String, flow: LayoutAppearance.Flow) throws -> EBookLayout {
        let lines = (1...64).map { "<p>Entry \($0). The river meets the sea beyond the eastern hills.</p>" }.joined()
        let ending = flow == .scrolled ? "<aside>Fin.</aside>" : ""
        let markup = """
        <html xmlns="http://www.w3.org/1999/xhtml"><head><style>
        body { writing-mode: \(direction); font-size: 22px }
        aside { writing-mode: horizontal-tb; font-size: 16px; width: 164px }
        #long { width: 100% }
        </style></head><body>
        <p id="before">竖排正文开始。</p>
        <aside><p>Horizontal note.</p><p><ruby>東京<rt>とうきょう</rt></ruby>の朝。</p>
        <p>Read the <span id="word">source</span> here.</p></aside>
        <p id="after">回到竖排正文。</p>
        <aside id="long">\(lines)</aside><p id="tail">竖排结尾。</p>
        \(ending)</body></html>
        """
        let book = try LayoutBook([markup], standalone: true)
        var appearance = LayoutAppearance(columns: .single)
        appearance.flow = flow
        return try EBookLayout(package: book, chapter: book.chapter(at: 0),
                               configuration: .init(viewport: .init(width: 490, height: 390), appearance: appearance))
    }

    @MainActor
    func testMixedWritingModeSnapshots() async throws {
        for direction in ["vertical-rl", "vertical-lr"] {
            let layout = try mixedLayout(direction, flow: .paginated)
            let chapter = layout.chapter
            let rtl = direction == "vertical-rl"
            XCTAssertEqual(layout.writingMode, rtl ? .verticalRightToLeft : .verticalLeftToRight)
            XCTAssertEqual(layout.pages.indices.map { layout.visibleText(onPage: $0) }.joined(), chapter.text.string)
            let before = try XCTUnwrap(chapter.element(withFragment: "before")?.range)
            let after = try XCTUnwrap(chapter.element(withFragment: "after")?.range)
            let span = try XCTUnwrap(chapter.element(withFragment: "word")?.range)
            let word = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "source", range: NSRange(span))))
            let block = try XCTUnwrap(layout.pages.first?.columns.first { $0.lines.first?.mode == .horizontal })
            XCTAssertEqual(block.bounds.width, 164, accuracy: 0.1)
            XCTAssertGreaterThanOrEqual(block.lines.count, 3)
            let start = try XCTUnwrap(layout.selectionRects(for: before, onPage: 0).first)
            let end = try XCTUnwrap(layout.selectionRects(for: after, onPage: 0).first)
            XCTAssertGreaterThan((rtl ? start : end).midX, block.bounds.maxX)
            XCTAssertLessThan((rtl ? end : start).midX, block.bounds.minX)
            let rect = try XCTUnwrap(layout.selectionRects(for: word, onPage: 0).first)
            XCTAssertTrue(block.bounds.contains(rect))
            let hit = try XCTUnwrap(layout.hit(at: .init(x: rect.midX, y: rect.midY), onPage: 0))
            XCTAssertTrue(word.contains(hit.logicalOffset))
            let caret = try XCTUnwrap(layout.selectionCaret(at: word.lowerBound, edge: .start, onPage: 0))
            let next = try XCTUnwrap(layout.selectionCaret(at: after.lowerBound, edge: .start, onPage: 0))
            XCTAssertGreaterThan(caret.bar.height, caret.bar.width)
            XCTAssertGreaterThan(next.bar.width, next.bar.height)
            let glyph = try XCTUnwrap(layout.selectionRects(for: word.lowerBound..<(word.lowerBound + 1), onPage: 0).first)
            let clip = glyph.insetBy(dx: glyph.width / 4, dy: glyph.height / 4)
            XCTAssertEqual(layout.continuousAnchorOffset(onPage: 0, in: clip), word.lowerBound)
            let reading = try XCTUnwrap(chapter.rubyReadings.first)
            let match = EBookChapter.RubySearchMatch(path: reading.path, base: reading.base, range: 0..<reading.text.length)
            let ruby = try XCTUnwrap(layout.rubySearchRects(for: match, onPage: 0).first)
            XCTAssertGreaterThan(ruby.width, ruby.height)
            XCTAssertTrue(block.bounds.contains(ruby))
            try await checkVerticalInlinePage(layout: layout, frames: [start, rect, ruby, end].map(\.platformRect),
                                              selection: before.lowerBound..<after.upperBound, spoken: word,
                                              label: "mixed \(direction)", match: match)

            let long = try XCTUnwrap(chapter.element(withFragment: "long")?.range)
            let first = try XCTUnwrap(layout.pageIndex(forLogicalOffset: long.lowerBound))
            let last = try XCTUnwrap(layout.pageIndex(forLogicalOffset: long.upperBound - 1))
            XCTAssertGreaterThan(first, 0)
            let index = first + 1
            guard index < last else { return XCTFail("Expected an interior horizontal continuation page") }
            XCTAssertTrue(layout.pages[index].columns.flatMap(\.lines).allSatisfy { $0.mode == .horizontal })
            let range = try XCTUnwrap(layout.logicalRange(onPage: index))
            let phrase = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "river", range: NSRange(range))))
            let detail = try XCTUnwrap(layout.selectionRects(for: phrase, onPage: index).first)
            XCTAssertEqual(layout.pageIndex(forSelector: try XCTUnwrap(chapter.selector(for: phrase))), index)
            try await checkVerticalInlinePage(layout: layout, frames: [detail].map(\.platformRect), selection: phrase,
                                              spoken: phrase, label: "continuation \(direction)", index: index)
        }
    }

    @MainActor
    private func checkVerticalInlinePage(layout: EBookLayout, frames: [CGRect], selection: Range<Int>,
                                         spoken: Range<Int>, label: String,
                                         match: EBookChapter.RubySearchMatch? = nil, index: Int = 0) async throws {
        let chapter = layout.chapter
        let searchRects = match.map { layout.rubySearchRects(for: $0, onPage: index) } ?? []
        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let renderer = EBookTextPageRenderer(system: { try system.render($0) }, mvg: metal.render)
        let budget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 1024, inFlight: 1)
        let limited = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device, budget: budget))
        let speech = EBookLayout.Highlight(markID: nil, range: spoken, color: .blue)
        let page = EBookNativePage(layout: layout, index: index, selection: selection, highlights: [speech], rubyMatch: match)
        for scale: CGFloat in [1, 2] {
            let snapshot = try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: page, pixelsPerPoint: scale))
            XCTAssertEqual(chapter.logicalRange(for: try XCTUnwrap(snapshot.selectionCFI)), selection)
            XCTAssertEqual(snapshot.selectionRects, layout.selectionRects(for: selection, onPage: index).map(\.platformRect))
            XCTAssertEqual(snapshot.highlightRects, [layout.selectionRects(for: spoken, onPage: index).map(\.platformRect)])
            let normal = try await EBookTextPageRenderer(system: { try system.render($0) }).render(snapshot)
            guard case .system = normal.path else { return XCTFail("Expected system drawing by default") }
            let width = normal.output.width, height = normal.output.height
            let cpu = try rgba(normal.output)
            let native = try rgba(width, height) { canvas in
                #if os(macOS)
                canvas.setShouldSmoothFonts(false)
                #endif
                canvas.translateBy(x: 0, y: CGFloat(height))
                canvas.scaleBy(x: scale, y: -scale)
                system.draw(page, in: canvas)
            }
            let result = try await renderer.render(snapshot)
            guard case .mvg = result.path else { return XCTFail("Unexpected vertical inline fallback") }
            let gpu = try rgba(result.output)
            let label = "\(label) \(scale)×"
            assertFixedPixels(native, cpu, label: "\(label) native")
            assertFixedPixels(cpu, gpu, label: "\(label) system/Metal")
            for frame in frames {
                let region = frame.applying(.init(scaleX: scale, y: scale)).integral
                guard CGRect(x: 0, y: 0, width: width, height: height).contains(region) else {
                    return XCTFail("Inline cell outside page")
                }
                func detail(_ bytes: [UInt8]) -> [UInt8] {
                    var pixels = [UInt8]()
                    for y in Int(region.minY)..<Int(region.maxY) {
                        let row = y * width
                        pixels += bytes[(row + Int(region.minX)) * 4..<(row + Int(region.maxX)) * 4]
                    }
                    return pixels
                }
                let ink = detail(cpu)
                XCTAssertTrue(ink.contains { $0 < 120 })
                assertFixedPixels(detail(native), ink, label: "\(label) native detail")
                assertFixedPixels(ink, detail(gpu), label: "\(label) detail")
            }
            if scale == 1 {
                let silent = EBookNativePage(layout: layout, index: index, selection: selection, rubyMatch: match)
                var variants = [(silent, snapshot.highlightRects[0])]
                if match != nil {
                    let noMatch = EBookNativePage(layout: layout, index: index, selection: selection, highlights: [speech])
                    variants.append((noMatch, searchRects.map(\.platformRect)))
                }
                for (quiet, expected) in variants {
                    let plain = try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: quiet))
                    let unmarked = try await renderer.render(plain)
                    guard case .mvg = unmarked.path else { return XCTFail("Unexpected vertical inline fallback") }
                    let plainGPU = try rgba(unmarked.output)
                    if layout.configuration.textBackend == .harfBuzz {
                        // A new dispatch can assign the same outline edges to different slots.
                        // Alternating the highlight must leave both frames byte-stable.
                        for pass in 1...4 {
                            let on = try await metal.render(snapshot)
                            let off = try await metal.render(plain)
                            XCTAssertTrue(try rgba(on) == gpu, "\(label) highlighted replay \(pass)")
                            XCTAssertTrue(try rgba(off) == plainGPU, "\(label) plain replay \(pass)")
                        }
                    }
                    for (after, before) in [(cpu, try rgba(system.render(plain))), (gpu, plainGPU)] {
                        let changed = stride(from: 0, to: after.count, by: 4).filter {
                            after[$0..<($0 + 4)] != before[$0..<($0 + 4)]
                        }
                        XCTAssertFalse(changed.isEmpty)
                        XCTAssertTrue(changed.allSatisfy { offset in
                            let point = CGPoint(x: Double(offset / 4 % width) + 0.5, y: Double(offset / 4 / width) + 0.5)
                            return expected.contains { $0.insetBy(dx: -1, dy: -1).contains(point) }
                        })
                    }
                }
                let fallback = try await EBookTextPageRenderer(system: { try system.render($0) }, mvg: limited.render).render(snapshot)
                guard case .fallback(.budget) = fallback.path else { return XCTFail("Expected vertical inline page fallback") }
                XCTAssertTrue(try rgba(fallback.output) == cpu)
            }
        }
    }

    @MainActor
    func testVerticalProseSnapshots() async throws {
        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let renderer = EBookTextPageRenderer(system: { try system.render($0) }, mvg: metal.render)
        for direction in ["vertical-rl", "vertical-lr"] {
            let layout = try verticalProseLayout(direction)
            let rtl = direction == "vertical-rl"
            XCTAssertEqual(layout.writingMode, rtl ? .verticalRightToLeft : .verticalLeftToRight)
            XCTAssertGreaterThan(layout.pages.count, 1)
            for index in [0, 1] {
                let range = try XCTUnwrap(layout.logicalRange(onPage: index))
                let lines = layout.pages[index].columns.flatMap(\.lines)
                let first = try XCTUnwrap(lines.first)
                let second = try XCTUnwrap(lines.dropFirst().first)
                XCTAssertTrue(rtl ? first.baseline.x > second.baseline.x : first.baseline.x < second.baseline.x)
                let start = try XCTUnwrap(layout.hit(at: .init(x: first.bounds.midX, y: first.bounds.midY), onPage: index))
                let end = try XCTUnwrap(layout.hit(at: .init(x: second.bounds.midX, y: second.bounds.midY), onPage: index))
                XCTAssertLessThan(start.logicalOffset, end.logicalOffset)
                guard start.logicalOffset < end.logicalOffset else { continue }
                let selection = start.logicalOffset..<end.logicalOffset
                let spoken = start.logicalOffset..<(start.logicalOffset + 2)
                let mark = EBookLayout.Highlight(markID: nil, range: spoken, color: .blue)
                let page = EBookNativePage(layout: layout, index: index, selection: selection, highlights: [mark])
                let quiet = EBookNativePage(layout: layout, index: index, selection: selection)
                for scale: CGFloat in [1, 2] {
                    let snapshot = try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: page, pixelsPerPoint: scale))
                    XCTAssertEqual(snapshot.selectionRects, layout.selectionRects(for: selection, onPage: index).map(\.platformRect))
                    XCTAssertGreaterThanOrEqual(snapshot.selectionRects.count, 2)
                    XCTAssertEqual(snapshot.highlightRects, [layout.selectionRects(for: spoken, onPage: index).map(\.platformRect)])
                    XCTAssertEqual(layout.chapter.logicalRange(for: try XCTUnwrap(snapshot.selectionCFI)), selection)
                    let cfi = try XCTUnwrap(snapshot.pageStartCFI)
                    XCTAssertEqual(layout.chapter.logicalPoint(for: cfi, affinity: .after), range.lowerBound)
                    let image = try system.render(snapshot)
                    let pixels = try rgba(image)
                    let native = try rgba(image.width, image.height) { canvas in
                        #if os(macOS)
                        canvas.setShouldSmoothFonts(false)
                        #endif
                        canvas.translateBy(x: 0, y: CGFloat(image.height))
                        canvas.scaleBy(x: scale, y: -scale)
                        system.draw(page, in: canvas)
                    }
                    let label = "\(direction) page \(index) \(scale)×"
                    assertFixedPixels(native, pixels, label: "\(label) native")
                    let output = try await renderer.render(snapshot)
                    guard case .mvg = output.path else { return XCTFail("Unexpected vertical prose fallback") }
                    let gpu = try rgba(output.output)
                    assertFixedPixels(pixels, gpu, label: "\(label) system/Metal")
                    if scale == 1 {
                        let silent = try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: quiet))
                        let baseline = try await renderer.render(silent)
                        guard case .mvg = baseline.path else { return XCTFail("Unexpected silent page fallback") }
                        for (painted, plain) in [(pixels, try rgba(system.render(silent))), (gpu, try rgba(baseline.output))] {
                            let changes = stride(from: 0, to: painted.count, by: 4).filter {
                                painted[$0..<($0 + 4)] != plain[$0..<($0 + 4)]
                            }
                            XCTAssertFalse(changes.isEmpty)
                            XCTAssertTrue(changes.allSatisfy { offset in
                                let pixel = offset / 4
                                let center = CGPoint(x: Double(pixel % image.width) + 0.5, y: Double(pixel / image.width) + 0.5)
                                return snapshot.highlightRects[0].contains { $0.insetBy(dx: -1, dy: -1).contains(center) }
                            })
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testVerticalProseWholePageFallback() async throws {
        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let budget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 1024, inFlight: 1)
        let limited = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device, budget: budget))
        let renderer = EBookTextPageRenderer(system: { try system.render($0) }, mvg: limited.render)
        for direction in ["vertical-rl", "vertical-lr"] {
            let layout = try verticalProseLayout(direction)
            let page = EBookNativePage(layout: layout, index: 0)
            let snapshot = try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: page))
            let normal = try await EBookTextPageRenderer(system: { try system.render($0) }).render(snapshot)
            guard case .system = normal.path else { return XCTFail("Expected system drawing by default") }
            let result = try await renderer.render(snapshot)
            guard case .fallback(.budget) = result.path else { return XCTFail("Expected whole-page budget fallback") }
            XCTAssertTrue(try rgba(result.output) == rgba(normal.output))
        }
    }

    @MainActor
    func testVerticalContinuousViewportSnapshots() async throws {
        for direction in ["vertical-rl", "vertical-lr"] {
            let layout = try verticalProseLayout(direction, flow: .scrolled)
            let mode = layout.writingMode
            let rtl = direction == "vertical-rl"
            XCTAssertEqual(mode, rtl ? .verticalRightToLeft : .verticalLeftToRight)
            let last = try XCTUnwrap(layout.pages.indices.last)
            let first = last - 1
            let a = try XCTUnwrap(layout.logicalRange(onPage: first))
            let b = try XCTUnwrap(layout.logicalRange(onPage: last))
            let selection = max(a.lowerBound, a.upperBound - 24)..<min(b.upperBound, b.lowerBound + 24)
            let seam: CGFloat = 420
            let viewport = CGRect(x: seam - 126, y: 0, width: 252, height: 340)
            func placements(speaking: Int?) throws -> [EBookTextViewportSnapshot.Placement] {
                try [first, last].map { index in
                    let spoken = index == first ? selection.lowerBound..<a.upperBound : b.lowerBound..<selection.upperBound
                    let marks: [EBookLayout.Highlight] = speaking == index
                        ? [.init(markID: nil, range: spoken, color: .blue)] : []
                    let native = EBookNativePage(layout: layout, index: index, selection: selection, highlights: marks)
                    let page = try XCTUnwrap(EBookTextPageSnapshot(continuous: native))
                    XCTAssertEqual(page.crop, layout.continuousFrame(onPage: index, mode: mode).platformRect)
                    let left = (index == first) != rtl
                    let x = seam - (left ? page.crop.maxX : page.crop.minX)
                    return .init(page: page, origin: CGPoint(x: x, y: 0))
                }
            }
            let pages = try placements(speaking: first)
            try await checkScrollStrips(pages, viewport: viewport, alongX: true, label: direction)
            let initial = try EBookTextViewportSnapshot(placements: pages, viewport: viewport)
            XCTAssertEqual(initial.fragments.map(\.placement.page.pageIndex), [first, last])
            XCTAssertThrowsError(try EBookTextViewportSnapshot(placements: pages.reversed(), viewport: viewport))
            for fragment in initial.fragments {
                let page = fragment.placement.page
                XCTAssertEqual(fragment.frame.midX > viewport.width / 2, (page.pageIndex == first) == rtl)
                XCTAssertEqual(layout.chapter.logicalRange(for: try XCTUnwrap(page.selectionCFI)), selection)
                let startCFI = try XCTUnwrap(page.pageStartCFI)
                XCTAssertEqual(layout.chapter.logicalPoint(for: startCFI, affinity: .after),
                               layout.logicalRange(onPage: page.pageIndex)?.lowerBound)
                let rect = try XCTUnwrap(fragment.selectionRects.first)
                let position = try XCTUnwrap(initial.locate(CGPoint(x: rect.midX, y: rect.midY)))
                XCTAssertEqual(position.page.pageIndex, page.pageIndex)
                let hit = try XCTUnwrap(layout.hit(at: position.pagePoint.bookPoint, onPage: page.pageIndex))
                XCTAssertTrue(selection.contains(hit.logicalOffset))
                let offset = try XCTUnwrap(layout.continuousAnchorOffset(onPage: page.pageIndex, in: fragment.visiblePageRect.bookRect))
                let anchor = try XCTUnwrap(layout.chapter.pointSelector(at: offset, affinity: .after))
                XCTAssertEqual(layout.chapter.logicalPoint(for: anchor, affinity: .after), offset)
                if page.pageIndex == first {
                    let inset = try XCTUnwrap(layout.continuousLeadingOffset(forLogicalOffset: offset, onPage: first, mode: mode))
                    XCTAssertGreaterThan(inset, 0)
                    XCTAssertLessThan(inset, page.crop.width)
                }
            }
            let shift: CGFloat = rtl ? -1 : 1
            let moved = viewport.offsetBy(dx: shift * 126.5, dy: 0)
            let advanced = try EBookTextViewportSnapshot(placements: pages, viewport: moved, pixelsPerPoint: 2)
            XCTAssertEqual(advanced.fragments.map(\.placement.page.pageIndex), [last])
            let visible = try XCTUnwrap(advanced.fragments.first).visiblePageRect
            XCTAssertEqual(rtl ? pages[1].page.crop.maxX - visible.maxX : visible.minX - pages[1].page.crop.minX,
                           0.5, accuracy: 0.001)
            let partial = try EBookTextViewportSnapshot(placements: pages, viewport: viewport.offsetBy(dx: shift * 7.5, dy: 0),
                                                       pixelsPerPoint: 2)
            let next = try EBookTextViewportSnapshot(placements: placements(speaking: last), viewport: viewport)
            let silent = try EBookTextViewportSnapshot(placements: placements(speaking: nil), viewport: viewport)
            try await checkScrollingPixels(initial, next, partial, advanced, silent, direction: direction)
        }
    }

    @MainActor
    func testMixedContinuousViewportSnapshots() async throws {
        for direction in ["vertical-rl", "vertical-lr"] {
            let layout = try mixedLayout(direction, flow: .scrolled)
            let rtl = direction == "vertical-rl"
            let mode = layout.writingMode
            XCTAssertEqual(mode, rtl ? .verticalRightToLeft : .verticalLeftToRight)
            let chapter = layout.chapter
            let text = chapter.text.string as NSString
            let word = try XCTUnwrap(Range(text.range(of: "source")))
            let continuation = try XCTUnwrap(layout.logicalRange(onPage: 1))
            let phrase = try XCTUnwrap(Range(text.range(of: rtl ? "eastern" : "river", range: NSRange(continuation))))
            let selection = word.lowerBound..<phrase.upperBound
            let last = try XCTUnwrap(layout.pages.indices.last)
            let block = try XCTUnwrap(layout.pages[last].columns.last)
            XCTAssertEqual(block.lines.first?.mode, .horizontal)
            XCTAssertEqual(block.bounds.width, 164, accuracy: 0.1)
            XCTAssertTrue(layout.continuousFrame(onPage: last, mode: mode).contains(block.bounds))
            func pages(speaking: Int?) throws -> [EBookTextPageSnapshot] {
                try [0, 1].map { index in
                    let marks: [EBookLayout.Highlight] = speaking == index
                        ? [.init(markID: nil, range: index == 0 ? word : phrase, color: .blue)] : []
                    let native = EBookNativePage(layout: layout, index: index, selection: selection, highlights: marks)
                    return try XCTUnwrap(EBookTextPageSnapshot(continuous: native))
                }
            }
            let captured = try pages(speaking: 0)
            let size = CGSize(width: 760, height: 390)
            let initial = try EBookTextViewportSnapshot(pages: captured, leadingOffset: 55, size: size)
            let next = try EBookTextViewportSnapshot(pages: pages(speaking: 1), leadingOffset: 55, size: size)
            let silent = try EBookTextViewportSnapshot(pages: pages(speaking: nil), leadingOffset: 55, size: size)
            XCTAssertEqual(initial.fragments.map(\.placement.page.pageIndex), [0, 1])
            for (index, view) in [initial, next].enumerated() {
                let fragment = view.fragments[index]
                let page = fragment.placement.page
                XCTAssertEqual(fragment.frame.midX > size.width / 2, (index == 0) == rtl)
                XCTAssertEqual(chapter.logicalRange(for: try XCTUnwrap(page.selectionCFI)), selection)
                XCTAssertEqual(chapter.logicalPoint(for: try XCTUnwrap(page.pageStartCFI), affinity: .after),
                               layout.logicalRange(onPage: index)?.lowerBound)
                let mark = try XCTUnwrap(fragment.highlightRects.first?.first)
                let point = CGPoint(x: mark.midX, y: mark.midY)
                XCTAssertTrue(fragment.selectionRects.contains { $0.contains(point) })
                let hit = try XCTUnwrap(view.locate(point))
                XCTAssertEqual(hit.page.pageIndex, index)
                let offset = try XCTUnwrap(layout.hit(at: hit.pagePoint.bookPoint, onPage: index)).logicalOffset
                XCTAssertTrue((index == 0 ? word : phrase).contains(offset))
                let glyph = try XCTUnwrap(layout.selectionRects(for: offset..<(offset + 1), onPage: index).first)
                let clip = glyph.insetBy(dx: glyph.width / 4, dy: glyph.height / 4)
                XCTAssertEqual(layout.continuousAnchorOffset(onPage: index, in: clip), offset)
                let anchor = try XCTUnwrap(chapter.pointSelector(at: offset, affinity: .after))
                let restored = try XCTUnwrap(chapter.logicalPoint(for: anchor, affinity: .after))
                let inset = try XCTUnwrap(layout.continuousLeadingOffset(forLogicalOffset: restored, onPage: index, mode: mode))
                XCTAssertEqual(inset, rtl ? page.crop.maxX - glyph.maxX : glyph.minX - page.crop.minX, accuracy: 0.01)
            }
            let partial = try EBookTextViewportSnapshot(pages: captured, leadingOffset: 62.5, size: size, pixelsPerPoint: 2)
            let advanced = try EBookTextViewportSnapshot(pages: captured, leadingOffset: captured[0].crop.width + 0.5,
                                                         size: CGSize(width: 320, height: 390), pixelsPerPoint: 2)
            XCTAssertEqual(advanced.fragments.map(\.placement.page.pageIndex), [1])
            let visible = try XCTUnwrap(advanced.fragments.first).visiblePageRect
            XCTAssertEqual(rtl ? captured[1].crop.maxX - visible.maxX : visible.minX - captured[1].crop.minX,
                           0.5, accuracy: 0.001)
            try await checkScrollingPixels(initial, next, partial, advanced, silent, direction: "mixed " + direction)
        }
    }

    @MainActor
    func testVerticalTableContinuousViewportSnapshots() async throws {
        try await checkOrdinaryTableViewports(["vertical-rl", "vertical-lr"])
    }

    @MainActor
    func testHorizontalTableContinuousViewportSnapshots() async throws {
        try await checkOrdinaryTableViewports(["horizontal-tb"])
    }

    @MainActor
    private func checkOrdinaryTableViewports(_ directions: [String]) async throws {
        for direction in directions {
            let horizontal = direction == "horizontal-tb"
            let layout = try ordinaryTableLayout(direction, flow: .scrolled)
            let rtl = direction == "vertical-rl"
            let mode = layout.writingMode
            XCTAssertEqual(mode, horizontal ? .horizontal : (rtl ? .verticalRightToLeft : .verticalLeftToRight))
            let indices = layout.pages.indices.filter { layout.pages[$0].table != nil }
            XCTAssertGreaterThan(indices.count, 2)
            let first = try XCTUnwrap(indices.first)
            let inline = try XCTUnwrap(layout.pages.firstIndex { !$0.inlineTables.isEmpty })
            let chapter = layout.chapter
            if horizontal {
                let grid = try XCTUnwrap(layout.pages[inline].inlineTables.first)
                let crop = layout.continuousFrame(onPage: inline, mode: mode)
                XCTAssertTrue(crop.contains(grid.frame))
                let source = chapter.text.string as NSString
                for word in ["港口物资记录", "以下是各码头的清单"] {
                    let range = try XCTUnwrap(Range(source.range(of: word)))
                    let rect = try XCTUnwrap(layout.selectionRects(for: range, onPage: inline).first)
                    XCTAssertTrue(crop.contains(rect))
                    if word == "港口物资记录" { XCTAssertLessThanOrEqual(rect.maxY, grid.frame.minY) }
                    else { XCTAssertGreaterThanOrEqual(rect.minY, grid.frame.maxY) }
                }
                let rows = indices.flatMap { layout.pages[$0].table?.fragment.cells ?? [] }
                    .compactMap { $0.source.id }.filter { $0.hasPrefix("dock-") }
                XCTAssertEqual(rows, (1...26).map { String(format: "dock-%02d", $0) })
                let end = source.range(of: "记录结束").location
                XCTAssertEqual(layout.pageIndex(forLogicalOffset: end), try XCTUnwrap(indices.last) + 1)
            }
            func length(_ rect: CGRect) -> CGFloat { horizontal ? rect.height : rect.width }
            func viewport(_ extent: CGFloat) -> CGSize {
                let sheet = layout.pages[inline].size
                return horizontal ? CGSize(width: sheet.width, height: extent) : CGSize(width: extent, height: sheet.height)
            }
            var compact = false
            for index in indices {
                let table = try XCTUnwrap(layout.pages[index].table)
                let crop = layout.continuousFrame(onPage: index, mode: mode)
                XCTAssertTrue(crop.contains(table.frame))
                XCTAssertFalse(table.needsScroll)
                XCTAssertEqual(length(crop.platformRect), length(table.frame.platformRect) + 64, accuracy: 0.01)
                compact = compact || length(crop.platformRect) < length(CGRect(origin: .zero, size: layout.pages[index].size.platformSize))
                let edge = rtl ? table.frame.minX : table.frame.maxX - 0.25
                let padding = horizontal
                    ? CGRect(x: table.frame.minX, y: table.frame.maxY - 0.25, width: table.frame.width, height: 0.25)
                    : CGRect(x: edge, y: table.frame.minY, width: 0.25, height: table.frame.height)
                XCTAssertNil(layout.continuousAnchorOffset(onPage: index, in: padding.bookRect))
                if index != first {
                    let header = try XCTUnwrap(table.fragment.cells.first { $0.repeatHeading })
                    let rect = header.rect.offsetBy(dx: table.frame.minX, dy: table.frame.minY)
                    let start = try XCTUnwrap(layout.logicalRange(onPage: index)).lowerBound
                    XCTAssertGreaterThan(start, header.source.range.upperBound)
                    XCTAssertEqual(layout.continuousAnchorOffset(onPage: index, in: rect), start)
                    let cfi = try XCTUnwrap(chapter.pointSelector(at: start, affinity: .after))
                    XCTAssertEqual(layout.pageIndex(forSelector: cfi), index)
                }
            }
            XCTAssertTrue(compact)
            let stack = [inline] + indices
            for (a, b) in zip(stack, stack.dropFirst()) {
                XCTAssertEqual(a + 1, b)
                let left = layout.pages[a], right = layout.pages[b]
                let before = try XCTUnwrap(left.table ?? left.inlineTables.first)
                let after = try XCTUnwrap(right.table)
                func dock(_ cell: EBookTableLayout.PlacedCell) -> Bool {
                    !cell.repeatHeading && cell.source.id?.hasPrefix("dock-") == true
                }
                let last = try XCTUnwrap(a == inline
                    ? before.fragment.cells.first { layout.tableCellText($0).hasSuffix("罗盘") }
                    : before.fragment.cells.last(where: dock))
                let next = try XCTUnwrap(after.fragment.cells.first(where: dock))
                let selection = last.source.range.lowerBound..<next.source.range.upperBound
                func capture(_ spoken: Int?) throws -> [EBookTextPageSnapshot] {
                    try [a, b].map { index in
                        let range = index == a ? last.source.range : next.source.range
                        let marks: [EBookLayout.Highlight] = spoken == index
                            ? [.init(markID: nil, range: range, color: .blue)] : []
                        let native = EBookNativePage(layout: layout, index: index, selection: selection, highlights: marks)
                        return try XCTUnwrap(EBookTextPageSnapshot(continuous: native))
                    }
                }
                let pages = try capture(a)
                let size = viewport(length(pages[0].crop) + length(pages[1].crop) - 80)
                let initial = try EBookTextViewportSnapshot(pages: pages, leadingOffset: 40, size: size)
                let advancedSpeech = try EBookTextViewportSnapshot(pages: capture(b), leadingOffset: 40, size: size)
                let silent = try EBookTextViewportSnapshot(pages: capture(nil), leadingOffset: 40, size: size)
                for (index, view, cell) in [(a, initial, last), (b, advancedSpeech, next)] {
                    XCTAssertEqual(view.fragments.map(\.placement.page.pageIndex), [a, b])
                    let fragment = try XCTUnwrap(view.fragments.first { $0.placement.page.pageIndex == index })
                    let page = fragment.placement.page
                    if horizontal { XCTAssertEqual(fragment.frame.minY == 0, index == a) }
                    else { XCTAssertEqual(fragment.frame.minX == 0, (index == b) == rtl) }
                    XCTAssertEqual(chapter.logicalRange(for: try XCTUnwrap(page.selectionCFI)), selection)
                    XCTAssertEqual(layout.pageIndex(forSelector: try XCTUnwrap(page.pageStartCFI)), index)
                    let mark = try XCTUnwrap(fragment.highlightRects.first?.first)
                    let point = CGPoint(x: mark.midX, y: mark.midY)
                    XCTAssertTrue(fragment.selectionRects.contains { $0.contains(point) })
                    let position = try XCTUnwrap(view.locate(point))
                    XCTAssertEqual(position.page.pageIndex, index)
                    let hit = try XCTUnwrap(layout.hit(at: position.pagePoint.bookPoint, onPage: index))
                    XCTAssertTrue(cell.source.range.contains(hit.logicalOffset))
                    let glyph = try XCTUnwrap(layout.selectionRects(for: hit.logicalOffset..<(hit.logicalOffset + 1),
                                                                    onPage: index).first)
                    let visible = glyph.insetBy(dx: glyph.width / 4, dy: glyph.height / 4)
                    let saved = try XCTUnwrap(layout.continuousAnchorOffset(onPage: index, in: visible))
                    XCTAssertEqual(saved, hit.logicalOffset)
                    let cfi = try XCTUnwrap(chapter.pointSelector(at: saved, affinity: .after))
                    XCTAssertEqual(layout.pageIndex(forSelector: cfi), index)
                    let restored = try XCTUnwrap(chapter.logicalPoint(for: cfi, affinity: .after))
                    let inset = try XCTUnwrap(layout.continuousLeadingOffset(forLogicalOffset: restored, onPage: index, mode: mode))
                    XCTAssertEqual(inset, horizontal ? glyph.minY - page.crop.minY :
                        (rtl ? page.crop.maxX - glyph.maxX : glyph.minX - page.crop.minX), accuracy: 0.01)
                }
                let partial = try EBookTextViewportSnapshot(pages: pages, leadingOffset: 47.5, size: size, pixelsPerPoint: 2)
                let advanced = try EBookTextViewportSnapshot(pages: pages, leadingOffset: length(pages[0].crop) + 0.5,
                    size: viewport(length(pages[1].crop) - 1), pixelsPerPoint: 2)
                XCTAssertEqual(advanced.fragments.map(\.placement.page.pageIndex), [b])
                let visible = try XCTUnwrap(advanced.fragments.first).visiblePageRect
                if horizontal { XCTAssertEqual(visible.minY, pages[1].crop.minY + 0.5, accuracy: 0.01) }
                else { XCTAssertEqual(visible.minX, pages[1].crop.minX + 0.5, accuracy: 0.01) }
                try await checkScrollingPixels(initial, advancedSpeech, partial, advanced, silent,
                                               direction: "table \(direction) \(a)-\(b)")
            }
        }
    }

    @MainActor
    private func checkScrollingPixels(_ initial: EBookTextViewportSnapshot, _ next: EBookTextViewportSnapshot,
                                      _ partial: EBookTextViewportSnapshot, _ advanced: EBookTextViewportSnapshot,
                                      _ silent: EBookTextViewportSnapshot, direction: String) async throws {
        let viewport = initial.crop
        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let renderer = EBookTextViewportRenderer(system: { try system.render($0) }, mvg: metal.render)
        let quietGPU = try await renderer.render(silent)
        guard case .mvg = quietGPU.path else { return XCTFail("Expected silent Metal viewport") }
        let baselines = [try rgba(system.render(silent)), try rgba(quietGPU.output)]
        for snapshot in [initial, next, partial, advanced] {
            let rendered = try await renderer.render(snapshot)
            guard case .mvg = rendered.path else { return XCTFail("Unexpected continuous viewport fallback") }
            let cpu = try rgba(system.render(snapshot)), gpu = try rgba(rendered.output)
            let origin = snapshot.crop.minY == 0 ? snapshot.crop.minX : snapshot.crop.minY
            assertFixedPixels(cpu, gpu, label: "scroll \(direction) \(origin) \(snapshot.pixelsPerPoint)×")
            if snapshot.crop == viewport {
                let ink = snapshot.fragments.flatMap { $0.highlightRects.flatMap { $0 } }
                let width = rendered.output.width
                for (painted, plain) in zip([cpu, gpu], baselines) {
                    let changed = stride(from: 0, to: painted.count, by: 4).filter {
                        painted[$0..<($0 + 4)] != plain[$0..<($0 + 4)]
                    }
                    XCTAssertFalse(changed.isEmpty)
                    XCTAssertTrue(changed.allSatisfy { offset in
                        let pixel = offset / 4
                        let point = CGPoint(x: Double(pixel % width) + 0.5, y: Double(pixel / width) + 0.5)
                        return ink.contains { $0.insetBy(dx: -1, dy: -1).contains(point) }
                    })
                }
            }
        }
        let normal = try await EBookTextViewportRenderer(system: { try system.render($0) }).render(initial)
        guard case .system = normal.path else { return XCTFail("Expected system viewport") }
        let firstPage = try XCTUnwrap(initial.fragments.first).placement.page
        let failing = EBookTextViewportRenderer(system: { try system.render($0) }, mvg: { _ in
            _ = try await metal.render(firstPage)
            throw EBookFallbackReason.missingResource
        })
        let recovered = try await failing.render(initial)
        guard case .fallback(.missingResource) = recovered.path else { return XCTFail("Expected full viewport replay") }
        XCTAssertTrue(try rgba(recovered.output) == rgba(normal.output))
    }

    private func scrollingTableLayout(vertical: Bool, prose: String? = nil,
                                      flow: LayoutAppearance.Flow = .paginated) throws -> EBookLayout {
        let ports = ["上海", "宁波", "青岛", "大连", "天津", "厦门", "福州", "深圳", "广州",
                     "湛江", "烟台", "海口", "北海", "温州", "台州", "泉州", "汕头", "珠海"]
        let cells = ports.indices.map { vertical ? "<td>\(ports[$0])</td>" : "<td>Port\($0)</td>" }.joined()
        let book: LayoutBook
        if let prose {
            let axis = vertical ? (prose == "horizontal-tb" ? "vertical-rl" : prose) : "horizontal-tb"
            book = try LayoutBook(["""
            <html xmlns="http://www.w3.org/1999/xhtml"><head><style>
            body { writing-mode: \(prose); font-size: 18px }
            table { writing-mode: \(axis); border-collapse: collapse }
            td { border: 1px solid #356; background-color: #e4ebe8 }
            </style></head><body><p>港口清单。</p>
            <table><tbody><tr>\(cells)</tr></tbody></table><p>清单结束。</p></body></html>
            """], standalone: true)
        } else {
            let style = vertical ? " style='writing-mode: vertical-rl'" : ""
            book = try LayoutBook(["<table\(style)><tbody><tr>\(cells)</tr></tbody></table>"])
        }
        var appearance = LayoutAppearance(columns: .single)
        appearance.flow = flow
        return try EBookLayout(package: book, chapter: book.chapter(at: 0),
                               configuration: .init(viewport: .init(width: 420, height: 320),
                                                    appearance: appearance))
    }

    @MainActor
    func testIndependentHorizontalTableContinuousSnapshots() async throws {
        try await checkIndependentTableViewports(["horizontal-tb"])
    }

    @MainActor
    func testIndependentVerticalTableContinuousSnapshots() async throws {
        try await checkIndependentTableViewports(["vertical-rl", "vertical-lr"])
    }

    @MainActor
    private func checkIndependentTableViewports(_ directions: [String]) async throws {
        for direction in directions {
            for vertical in [true, false] {
                let layout = try scrollingTableLayout(vertical: vertical, prose: direction, flow: .scrolled)
                let rtl = direction == "vertical-rl"
                let mode = layout.writingMode
                let horizontal = direction == "horizontal-tb"
                XCTAssertEqual(mode, horizontal ? .horizontal : (rtl ? .verticalRightToLeft : .verticalLeftToRight))
                let index = try XCTUnwrap(layout.pages.firstIndex { $0.table?.needsScroll == true })
                let table = try XCTUnwrap(layout.pages[index].table)
                XCTAssertEqual(table.needsVerticalScroll, vertical)
                XCTAssertEqual(table.needsHorizontalScroll, !vertical)
                XCTAssertNil(try EBookTextPageSnapshot(continuous: .init(layout: layout, index: index, tableOnly: true)))
                XCTAssertNil(layout.continuousAnchorOffset(onPage: index, in: table.frame))
                let chapter = layout.chapter
                let text = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "清单结束")))
                let after = try XCTUnwrap(layout.pageIndex(forLogicalOffset: text.lowerBound))
                XCTAssertEqual(after, index + 1)
                let cells = table.fragment.cells
                XCTAssertEqual(cells.count, 18)
                let selection = try XCTUnwrap(cells.first).source.range.lowerBound..<text.upperBound
                func capture(_ page: Int, _ offset: CGFloat, _ spoken: Range<Int>?) throws -> EBookTextPageSnapshot {
                    let marks: [EBookLayout.Highlight] = spoken.map { [.init(markID: nil, range: $0, color: .blue)] } ?? []
                    let native = EBookNativePage(layout: layout, index: page, selection: selection, highlights: marks,
                                                 tableOffset: offset)
                    return try XCTUnwrap(EBookTextPageSnapshot(continuous: native))
                }
                let scrolling = EBookMetalSurface()
                let reference = try EBookMetalPageRenderer.makeDefault()
                func staticPage(_ index: Int, _ offset: CGFloat) throws -> EBookTextPageSnapshot {
                    try XCTUnwrap(EBookTextPageSnapshot(continuous: .init(layout: layout, index: index,
                                                                         tableOffset: offset)))
                }
                let tableSize = CGSize(width: 220, height: 220)
                for (inner, outer, reuse) in [(CGFloat(0), CGFloat(0), false), (0, 12, true),
                                               (table.maximumScrollOffset, 12, false),
                                               (table.maximumScrollOffset, 8, true)] {
                    let view = try EBookTextViewportSnapshot(pages: [staticPage(index, inner), staticPage(after, 0)],
                                                               leadingOffset: outer, size: tableSize, pixelsPerPoint: 2)
                    let image = try await scrolling.display(.viewport(view))
                    XCTAssertEqual(scrolling.reusedPixels > 0, reuse, direction)
                    let full = try await reference.render(view)
                    XCTAssertTrue(try rgba(image) == rgba(full), "table strip \(direction)")
                }
                await scrolling.releaseResources().value
                // Reuse the prose page while only the inner table moves.
                let prose = try capture(after, 0, nil)
                let spokenProse = try capture(after, 0, text)
                for cell in [try XCTUnwrap(cells.first), cells[cells.count / 2], try XCTUnwrap(cells.last)] {
                    let offset = try XCTUnwrap(layout.tableScrollOffset(for: cell.source.range.lowerBound, onPage: index))
                    let reading = try capture(index, offset, cell.source.range)
                    let quiet = try capture(index, offset, nil)
                    let extent = horizontal ? reading.crop.height : reading.crop.width
                    let size = horizontal
                        ? CGSize(width: reading.crop.width, height: extent + prose.crop.height - 16)
                        : CGSize(width: extent + prose.crop.width - 16, height: reading.crop.height)
                    if horizontal {
                        XCTAssertEqual(reading.crop.maxY, table.frame.maxY + table.frame.minY, accuracy: 0.01)
                    }
                    func view(_ tablePage: EBookTextPageSnapshot, _ body: EBookTextPageSnapshot,
                              _ start: CGFloat = 8, _ scale: CGFloat = 1) throws -> EBookTextViewportSnapshot {
                        try EBookTextViewportSnapshot(pages: [tablePage, body], leadingOffset: start,
                                                      size: size, pixelsPerPoint: scale)
                    }
                    let initial = try view(reading, prose)
                    let next = try view(quiet, spokenProse)
                    let silent = try view(quiet, prose)
                    let partial = try view(reading, prose, 36.5, 2)
                    let advanced = try view(quiet, spokenProse, extent - 1, 2)
                    XCTAssertNil(advanced.fragments.first?.visibleTableContentRect)
                    XCTAssertTrue(advanced.fragments.first?.selectionRects.isEmpty == true)
                    let first = try XCTUnwrap(initial.fragments.first)
                    let window = try XCTUnwrap(reading.tableViewport)
                    XCTAssertEqual(window.offset, offset)
                    XCTAssertEqual(first.frame.minX > 0, rtl)
                    XCTAssertEqual(first.visibleTableContentRect?.origin, table.displacement(offset).platformPoint)
                    let clipped = try XCTUnwrap(partial.fragments.first?.visibleTableContentRect)
                    if horizontal {
                        XCTAssertLessThan(clipped.height, table.frame.height)
                        XCTAssertEqual(clipped.minY, table.displacement(offset).y + 4.5, accuracy: 0.01)
                        XCTAssertEqual(clipped.minX, table.displacement(offset).x, accuracy: 0.01)
                        // Use an edge parallel to the pan: the trailing edge can cut through a glyph.
                        let padding = vertical
                            ? CGRect(x: table.frame.minX, y: table.frame.minY, width: 0.25, height: table.frame.height)
                            : CGRect(x: table.frame.minX, y: table.frame.maxY - 0.25, width: table.frame.width, height: 0.25)
                        XCTAssertNil(layout.firstVisibleTextOffset(onPage: index, in: padding.bookRect, tableOffset: offset))
                        XCTAssertNil(layout.continuousAnchorOffset(onPage: index, in: padding.bookRect, tableOffset: offset))
                    } else {
                        XCTAssertLessThan(clipped.width, table.frame.width)
                        XCTAssertEqual(clipped.minX, table.displacement(offset).x + (rtl ? 0 : 4.5), accuracy: 0.01)
                    }
                    for viewport in [initial, partial, next] {
                        XCTAssertEqual(viewport.fragments.map(\.placement.page.pageIndex), [index, after])
                        let speaking = viewport.fragments[0].highlightRects.isEmpty ? 1 : 0
                        let fragment = viewport.fragments[speaking]
                        let mark = try XCTUnwrap(fragment.highlightRects.first?.first)
                        let point = CGPoint(x: mark.midX, y: mark.midY)
                        XCTAssertTrue(fragment.selectionRects.contains { $0.contains(point) })
                        let position = try XCTUnwrap(viewport.locate(point))
                        XCTAssertEqual(chapter.logicalRange(for: try XCTUnwrap(position.page.selectionCFI)), selection)
                        if speaking == 1 {
                            XCTAssertNil(position.tablePoint)
                            let hit = try XCTUnwrap(layout.hit(at: position.pagePoint.bookPoint, onPage: after))
                            XCTAssertTrue(text.contains(hit.logicalOffset))
                            continue
                        }
                        let local = try XCTUnwrap(position.tablePoint)
                        XCTAssertTrue(try XCTUnwrap(fragment.visibleTableContentRect).contains(local))
                        let hit = try XCTUnwrap(layout.tableHit(at: local.bookPoint, onPage: index))
                        XCTAssertTrue(cell.source.range.contains(hit.logicalOffset))
                        let glyph = try XCTUnwrap(layout.tableSelectionRects(for: hit.logicalOffset..<(hit.logicalOffset + 1),
                                                                             onPage: index).first)
                        let visible = window.pageRect(glyph).intersection(fragment.visiblePageRect.bookRect)
                        let exposure = visible.insetBy(dx: visible.width / 4, dy: visible.height / 4)
                        let saved = try XCTUnwrap(layout.continuousAnchorOffset(onPage: index, in: exposure,
                                                                               tableOffset: window.offset))
                        XCTAssertEqual(saved, hit.logicalOffset)
                        let cfi = try XCTUnwrap(chapter.pointSelector(at: saved, affinity: .after))
                        XCTAssertEqual(layout.pageIndex(forSelector: cfi), index)
                        let restored = try XCTUnwrap(chapter.logicalPoint(for: cfi, affinity: .after))
                        XCTAssertEqual(restored, saved)
                        let inner = try XCTUnwrap(layout.tableScrollOffset(for: restored, onPage: index))
                        let outer = try XCTUnwrap(layout.continuousLeadingOffset(forLogicalOffset: restored,
                                                                                 onPage: index, mode: mode))
                        let target = table.viewport(at: inner).pageRect(glyph)
                        let expected = horizontal ? target.minY - reading.crop.minY
                            : (rtl ? reading.crop.maxX - target.maxX : target.minX - reading.crop.minX)
                        XCTAssertEqual(outer, expected, accuracy: 0.01)
                    }
                    let axis = vertical ? "vertical" : "wide"
                    try await checkScrollingPixels(initial, next, partial, advanced, silent,
                                                   direction: "nested \(direction) \(axis) inner=\(offset)")
                }
            }
        }
    }

    @MainActor
    func testWideTableScrollSnapshots() async throws {
        try await checkTableScrollSnapshots(vertical: false)
    }

    @MainActor
    func testVerticalTableScrollSnapshots() async throws {
        try await checkTableScrollSnapshots(vertical: true)
    }

    @MainActor
    func testIndependentVerticalTableSnapshots() async throws {
        for mode in ["vertical-rl", "vertical-lr"] {
            for vertical in [true, false] {
                try await checkTableScrollSnapshots(vertical: vertical, prose: mode)
            }
        }
    }

    @MainActor
    private func checkTableScrollSnapshots(vertical: Bool, prose: String? = nil) async throws {
        let layout = try scrollingTableLayout(vertical: vertical, prose: prose)
        let index = try XCTUnwrap(layout.pages.firstIndex { $0.table?.needsScroll == true })
        let table = try XCTUnwrap(layout.pages[index].table)
        XCTAssertEqual(table.needsVerticalScroll, vertical)
        XCTAssertEqual(table.needsHorizontalScroll, !vertical)
        let label = (prose.map { $0 + " independent " } ?? "") + (vertical ? "vertical table" : "wide table")
        if let prose {
            XCTAssertEqual(layout.writingMode, prose == "vertical-rl" ? .verticalRightToLeft : .verticalLeftToRight)
            XCTAssertGreaterThan(index, 0)
            XCTAssertLessThan(index + 1, layout.pages.count)
            XCTAssertEqual(table.viewport(at: -10).contentOrigin, table.frame.origin)
            XCTAssertEqual(table.viewport(at: table.maximumScrollOffset + 20).contentOrigin,
                           table.viewport(at: table.maximumScrollOffset).contentOrigin)
        }
        let cells = table.fragment.cells
        XCTAssertEqual(cells.count, 18)
        let first = try XCTUnwrap(cells.first)
        let last = try XCTUnwrap(cells.last)
        let selection = first.source.range.lowerBound..<last.source.range.upperBound
        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let coordinator = EBookTextPageRenderer(system: { try system.render($0) }, mvg: metal.render)
        let speech = EBookLayout.Highlight(markID: nil, range: last.source.range, color: .blue)
        let page = EBookNativePage(layout: layout, index: index, selection: selection,
                                   highlights: [speech], tableOnly: true)
        let backing = try XCTUnwrap(EBookTextPageSnapshot(page))
        XCTAssertEqual(backing.crop.width, table.fragment.width, accuracy: 0.001)
        XCTAssertEqual(backing.selectionRects.count, layout.tableSelectionRects(for: selection, onPage: index).count)
        XCTAssertEqual(backing.crop.height, table.fragment.height, accuracy: 0.001)
        let image = try system.render(backing)
        let native = try rgba(image.width, image.height) { context in
            #if os(macOS)
            // Compare the same glyph coverage as the system snapshot bitmap.
            context.setShouldSmoothFonts(false)
            #endif
            context.translateBy(x: 0, y: CGFloat(image.height))
            context.scaleBy(x: 1, y: -1)
            context.clip(to: CGRect(origin: .zero, size: backing.crop.size))
            system.draw(page, in: context)
        }
        assertFixedPixels(native, try rgba(image), label: "\(label) native backing")
        let result = try await coordinator.render(backing)
        guard case .mvg = result.path else { return XCTFail("Expected complete Metal backing") }
        assertFixedPixels(try rgba(image), try rgba(result.output), label: "\(label) backing system/Metal")
        let end = table.maximumScrollOffset
        let viewport = CGRect(origin: .zero, size: table.frame.size.platformSize)
        #if os(macOS)
        let scroll = NSScrollView(frame: viewport)
        final class TableImageView: NSImageView {
            override var isFlipped: Bool { true }
        }
        let content = TableImageView(frame: CGRect(origin: .zero, size: backing.crop.size))
        content.image = NSImage(cgImage: image, size: backing.crop.size)
        scroll.documentView = content
        #else
        let scroll = UIScrollView(frame: viewport)
        let content = UIImageView(image: UIImage(cgImage: image))
        content.frame = CGRect(origin: .zero, size: backing.crop.size)
        scroll.addSubview(content)
        scroll.contentSize = backing.crop.size
        #endif
        for cell in [first, cells[9], last] {
            let offset = try XCTUnwrap(layout.tableScrollOffset(for: cell.source.range.lowerBound, onPage: index))
            if cell.source.path == first.source.path { XCTAssertEqual(offset, 0) }
            else if cell.source.path == last.source.path { XCTAssertEqual(offset, end) }
            else { XCTAssertTrue(offset > 0 && offset < end) }
            #if os(macOS)
            scroll.contentView.scroll(to: table.displacement(offset).platformPoint)
            let actual = table.contentOffset(scroll.documentVisibleRect.bookRect)
            #else
            scroll.setContentOffset(table.displacement(offset).platformPoint, animated: false)
            let actual = table.contentOffset(scroll.bounds.bookRect)
            #endif
            XCTAssertEqual(actual, offset, accuracy: 1)
            let delta = table.displacement(actual)
            let crop = table.frame.offsetBy(dx: delta.x, dy: delta.y)
            let line = try XCTUnwrap(cell.lines.first)
            let local = CGPoint(x: line.bounds.midX - delta.x, y: line.bounds.midY - delta.y)
            XCTAssertTrue(viewport.contains(local))
            let hit = try XCTUnwrap(layout.tableHit(at: .init(x: local.x + delta.x, y: local.y + delta.y), onPage: index))
            XCTAssertTrue(cell.source.range.contains(hit.logicalOffset))
            let point = try XCTUnwrap(layout.chapter.pointSelector(at: hit.logicalOffset, affinity: .after))
            XCTAssertEqual(layout.chapter.logicalPoint(for: point, affinity: .after), hit.logicalOffset)
            for scale: CGFloat in [1, 2] {
                let visible = try XCTUnwrap(EBookTextPageSnapshot(page, crop: crop.platformRect, pixelsPerPoint: scale))
                XCTAssertEqual(layout.chapter.logicalRange(for: try XCTUnwrap(visible.selectionCFI)), selection)
                XCTAssertTrue(visible.selectionRects.contains { $0.contains(local) })
                let ink = visible.highlightRects.flatMap { $0 }
                if offset == end { XCTAssertTrue(ink.contains { $0.contains(local) }) }
                else { XCTAssertTrue(ink.isEmpty) }
                let output = try await coordinator.render(visible)
                guard case .mvg = output.path else { return XCTFail("Unexpected scrolling table fallback") }
                assertFixedPixels(try rgba(system.render(visible)), try rgba(output.output),
                                  label: "\(label) offset=\(offset) \(scale)× system/Metal")
            }
            guard prose != nil else { continue }
            let mark = EBookLayout.Highlight(markID: nil, range: cell.source.range, color: .blue)
            let moved = EBookNativePage(layout: layout, index: index, selection: selection,
                                        highlights: [mark], tableOffset: actual)
            let window = try XCTUnwrap(moved.tableViewport)
            let pagePoint = CGPoint(x: local.x + table.frame.minX, y: local.y + table.frame.minY)
            let mapped = try XCTUnwrap(window.contentPoint(pagePoint.bookPoint))
            XCTAssertEqual(layout.tableHit(at: mapped, onPage: index)?.logicalOffset, hit.logicalOffset)
            XCTAssertNil(window.contentPoint(.zero))
            XCTAssertEqual(layout.pageIndex(forSelector: point), index)
            XCTAssertEqual(layout.readingAnchorVisibility(at: hit.logicalOffset, onPage: index,
                                                         in: table.frame, tableOffset: actual), true)
            let anchor = try XCTUnwrap(layout.firstVisibleTextOffset(onPage: index, in: table.frame, tableOffset: actual))
            let cfi = try XCTUnwrap(layout.chapter.pointSelector(at: anchor, affinity: .after))
            XCTAssertEqual(layout.pageIndex(forSelector: cfi), index)
            XCTAssertEqual(layout.chapter.logicalPoint(for: cfi, affinity: .after), anchor)
            for scale: CGFloat in [1, 2] {
                let snapshot = try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: moved, pixelsPerPoint: scale))
                XCTAssertEqual(snapshot.tableViewport?.contentOrigin, window.contentOrigin)
                XCTAssertEqual(snapshot.selectionCFI, backing.selectionCFI)
                XCTAssertEqual(snapshot.pageStartCFI, backing.pageStartCFI)
                XCTAssertTrue(snapshot.selectionRects.contains { $0.contains(pagePoint) })
                XCTAssertTrue(snapshot.selectionRects.allSatisfy { table.frame.contains($0.bookRect) })
                let ink = snapshot.highlightRects.flatMap { $0 }
                XCTAssertTrue(ink.contains { $0.contains(pagePoint) })
                XCTAssertTrue(ink.allSatisfy { table.frame.contains($0.bookRect) })
                let normal = try await EBookTextPageRenderer(system: { try system.render($0) }).render(snapshot)
                guard case .system = normal.path else { return XCTFail("Expected system by default") }
                let expected = try rgba(normal.output)
                let native = try rgba(normal.output.width, normal.output.height) { context in
                    #if os(macOS)
                    context.setShouldSmoothFonts(false)
                    #endif
                    context.translateBy(x: 0, y: CGFloat(normal.output.height))
                    context.scaleBy(x: scale, y: -scale)
                    system.draw(moved, in: context)
                }
                let name = "\(label) page offset=\(actual) \(scale)×"
                assertFixedPixels(native, expected, label: name + " native")
                let rendered = try await coordinator.render(snapshot)
                guard case .mvg = rendered.path else { return XCTFail("Expected full Metal page") }
                assertFixedPixels(expected, try rgba(rendered.output), label: name + " system/Metal")
                if scale == 1 {
                    let quiet = EBookNativePage(layout: layout, index: index, selection: selection, tableOffset: actual)
                    let silent = try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: quiet))
                    let plain = try await coordinator.render(silent)
                    guard case .mvg = plain.path else { return XCTFail("Expected Metal without speech") }
                    for (on, off) in [(expected, try rgba(system.render(silent))),
                                      (try rgba(rendered.output), try rgba(plain.output))] {
                        let changed = stride(from: 0, to: on.count, by: 4).filter {
                            on[$0..<($0 + 4)] != off[$0..<($0 + 4)]
                        }
                        XCTAssertFalse(changed.isEmpty)
                        XCTAssertTrue(changed.allSatisfy { byte in
                            let pixel = byte / 4
                            let point = CGPoint(x: CGFloat(pixel % normal.output.width) + 0.5,
                                                y: CGFloat(pixel / normal.output.width) + 0.5)
                            return ink.contains { $0.insetBy(dx: -1, dy: -1).contains(point) }
                        })
                    }
                }
                if scale == 1 && offset == end {
                    let failure = EBookTextPageRenderer(system: { try system.render($0) }, mvg: { _ in
                        _ = try await metal.render(backing)
                        throw EBookFallbackReason.missingResource
                    })
                    let recovered = try await failure.render(snapshot)
                    guard case .fallback(.missingResource) = recovered.path else { return XCTFail("Expected page fallback") }
                    XCTAssertTrue(try rgba(recovered.output) == expected)
                }
            }
        }
    }

    @MainActor
    func testWideTableWholePageFallback() async throws {
        try await checkTableWholePageFallback(vertical: false)
    }

    @MainActor
    func testVerticalTableWholePageFallback() async throws {
        try await checkTableWholePageFallback(vertical: true)
    }

    @MainActor
    private func checkTableWholePageFallback(vertical: Bool) async throws {
        let layout = try scrollingTableLayout(vertical: vertical)
        let index = try XCTUnwrap(layout.pages.firstIndex { $0.table?.needsScroll == true })
        let table = try XCTUnwrap(layout.pages[index].table)
        let page = EBookNativePage(layout: layout, index: index, tableOnly: true)
        let backing = try XCTUnwrap(EBookTextPageSnapshot(page))
        let delta = table.displacement(table.maximumScrollOffset)
        let trailing = table.frame.offsetBy(dx: delta.x, dy: delta.y)
        let partial = try XCTUnwrap(EBookTextPageSnapshot(page, crop: trailing.platformRect))
        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let renderer = EBookTextPageRenderer(system: { try system.render($0) }, mvg: { _ in
            _ = try await metal.render(partial)
            throw EBookFallbackReason.missingResource
        })
        let full = try XCTUnwrap(EBookTextPageSnapshot(EBookNativePage(layout: layout, index: index)))
        for snapshot in [backing, full] {
            let output = try await renderer.render(snapshot)
            guard case .fallback(.missingResource) = output.path else { return XCTFail("Expected full replay") }
            XCTAssertTrue(try rgba(output.output) == rgba(system.render(snapshot)))
        }
    }

    @MainActor
    func testHorizontalTableWholePageFallback() async throws {
        try await checkTableFragmentFallback(tableArtworkLayout())
    }

    @MainActor
    func testVerticalProseTableFallback() async throws {
        for mode in ["vertical-rl", "vertical-lr"] {
            try await checkTableFragmentFallback(ordinaryTableLayout(mode))
        }
    }

    @MainActor
    private func checkTableFragmentFallback(_ layout: EBookLayout) async throws {
        let system = SystemPageRenderer()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let budget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 1024, inFlight: 1)
        let limited = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device, budget: budget))
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device))
        let indices = layout.pages.indices.filter { layout.pages[$0].table != nil || !layout.pages[$0].inlineTables.isEmpty }
        XCTAssertGreaterThan(indices.count, 3)
        for index in indices {
            let native = layout.pages[index]
            let table = try XCTUnwrap(native.table ?? native.inlineTables.first)
            let selection = try XCTUnwrap(layout.logicalRange(onPage: index))
            let body = try XCTUnwrap(table.fragment.cells.last { !$0.repeatHeading && !$0.lines.isEmpty })
            let mark = EBookLayout.Highlight(markID: nil, range: body.source.range, color: .blue)
            let page = EBookNativePage(layout: layout, index: index, selection: selection, highlights: [mark])
            let snapshot = try XCTUnwrap(EBookTextPageSnapshot(paginatedInline: page))
            XCTAssertFalse(snapshot.highlightRects.flatMap { $0 }.isEmpty)
            let expected = try rgba(system.render(snapshot))
            let constrained = EBookTextPageRenderer(system: { try system.render($0) }, mvg: limited.render)
            let recovered = try await constrained.render(snapshot)
            guard case .fallback(.budget) = recovered.path else { return XCTFail("Expected a whole-page table fallback") }
            XCTAssertTrue(try rgba(recovered.output) == expected)

            let header = try XCTUnwrap(table.fragment.cells.first { $0.repeatHeading } ?? table.fragment.cells.first)
            let headRect = header.rect.offsetBy(dx: table.frame.minX, dy: table.frame.minY)
            let partial = try XCTUnwrap(EBookTextPageSnapshot(page, crop: headRect.platformRect))
            let renderer = EBookTextPageRenderer(system: { try system.render($0) }, mvg: { _ in
                _ = try await metal.render(partial)
                throw EBookFallbackReason.missingResource
            })
            let lateFailure = try await renderer.render(snapshot)
            guard case .fallback(.missingResource) = lateFailure.path else { return XCTFail("Expected full replay after a fragment error") }
            XCTAssertTrue(try rgba(lateFailure.output) == expected)
        }
    }
}

final class LayoutTests: XCTestCase {
    private func originX(_ needle: String, chapter: ParsedChapter, layout: EBookLayout) throws -> Double {
        let start = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: needle))?.lowerBound, needle)
        let page = try XCTUnwrap(layout.pageIndex(forLogicalOffset: start))
        return try XCTUnwrap(layout.selectionRects(for: start..<(start + 1), onPage: page).first).minX
    }

    func testReflowCodeWhitespaceAndBlockInsets() throws {
        let book = try LayoutBook(["""
        <style>.sample {white-space:pre-wrap; tab-size:4} .fold {white-space:pre-line}</style>
        <p>base</p><div style="padding-left:9px"><p style="margin-left:15px">nested</p></div>
        <p style="margin-left:100pt">deep</p>
        <p class="sample">  A  <span>B</span>\n\tC</p><pre style="tab-size:32px">\tD</pre>
        <p class="fold"> a  b\n   c  d </p><p style="white-space:normal"> q\t  r </p>
        <pre style="tab-size:0">\tZero</pre><p style="white-space:break-spaces">  end   here</p>
        """])
        let chapter = try book.chapter(at: 0)
        let text = chapter.text.string
        XCTAssertTrue(text.contains("  A  B\n\tC"), text)
        XCTAssertTrue(text.contains("a b\nc d"), text)
        XCTAssertTrue(text.contains("q r"), text)
        XCTAssertTrue(text.contains("  end   here"), text)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 450, height: 720), appearance: .init()))
        func x(_ word: String) throws -> Double { try originX(word, chapter: chapter, layout: layout) }
        let base = try x("base")
        XCTAssertEqual(try x("nested") - base, 24, accuracy: 0.2)
        XCTAssertEqual(try x("deep") - base, 100 * 4 / 3, accuracy: 0.2)
        XCTAssertEqual(try x("C") - base, 2 * (try x("A") - base), accuracy: 0.2)
        XCTAssertEqual(try x("D") - base, 32, accuracy: 0.2)
        XCTAssertEqual(try x("Zero") - base, 0, accuracy: 0.2)
    }

    func testReflowWhiteSpaceWrapping() throws {
        let words = String(repeating: "word ", count: 10)
        for mode in ["nowrap", "pre", "pre-wrap", "break-spaces", "normal", "pre-line"] {
            let book = try LayoutBook(["<p style='white-space:\(mode)'>\(words)</p>"])
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                configuration: .init(viewport: .init(width: 250, height: 720), appearance: .init()))
            let lines = layout.pages.flatMap(\.columns).flatMap(\.lines)
            XCTAssertEqual(lines.count == 1, mode == "nowrap" || mode == "pre", mode)
        }
    }

    func testReflowBoxAndAuthoredBorders() throws {
        let book = try LayoutBook(["""
        <div style="background-color:red;height:180px"><p style="font-size:xx-large">Title</p></div>
        <p>After</p><table><tr><td>plain</td></tr></table>
        <table><tr><td style="border-bottom:2px solid red">rule</td></tr></table>
        """])
        let chapter = try book.chapter(at: 0)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 450, height: 720), appearance: .init()))
        let box = try XCTUnwrap(layout.flowBoxFragments(onPage: 0).first)
        XCTAssertEqual(box.rect.height, 180, accuracy: 2)
        let start = (chapter.text.string as NSString).range(of: "After").location
        let after = try XCTUnwrap(layout.selectionRects(for: start..<(start + 1), onPage: 0).first)
        XCTAssertGreaterThanOrEqual(after.minY, box.rect.maxY - 1)
        let tables = layout.pages.flatMap { $0.inlineTables + [$0.table].compactMap { $0 } }
        XCTAssertEqual(tables.map { borderCount($0.fragment, layout: layout) }, [0, 1])
    }

    #if os(macOS)
    func testReflowDeclaredWeightsAndSynthesis() throws {
        let directory = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental")
        var book = try LayoutBook(["""
        <style>
          @font-face { font-family: Sample; src:url(a.ttf); font-weight:400 }
          @font-face { font-family: Sample; src:url(b.ttf); font-weight:500 }
          @font-face { font-family: Single; src:url(a.ttf) }
          @font-face { font-family: Heavy; src:url(a.ttf); font-weight:700 }
          p { font-family:Sample; font-size:32px }
        </style>
        <p>WWW<span style="font-weight:500">WWW</span><span style="font-weight:450">WWW</span></p>
        <p style="font-family:Single"><strong>WWW<span style="font-synthesis:none">WWW</span><span style="font-synthesis-weight:none">WWW</span></strong></p>
        <p style="font-family:Heavy;font-weight:700">WWW</p>
        """])
        book.testFonts = ["a.ttf": try Data(contentsOf: directory.appendingPathComponent("Arial.ttf")),
                          "b.ttf": try Data(contentsOf: directory.appendingPathComponent("Georgia.ttf"))]
        let chapter = try book.chapter(at: 0)
        let typography = try EBookTypography(chapter: chapter, stylesheet: EBookCSS(chapter: chapter, publication: book),
                                            appearance: .init(), publication: book)
        let hb = try typography.hbText(typography.attributed, chapter: chapter, mode: .horizontal)
        let widths = try NSRegularExpression(pattern: "WWW").matches(in: typography.attributed.string,
            range: NSRange(0..<typography.attributed.length)).map {
                try hb.measure($0.range.location..<NSMaxRange($0.range), extent: 500).width
            }
        guard widths.count == 7 else { return XCTFail("Missing samples") }
        XCTAssertNotEqual(widths[0], widths[1])
        XCTAssertEqual(widths[1], widths[2], accuracy: 0.01)
        XCTAssertGreaterThan(widths[3], widths[0] + 1)
        for index in 4...6 { XCTAssertEqual(widths[index], widths[0], accuracy: 0.01) }
    }
    #endif

    func testReflowInheritedHyphenation() throws {
        for css in ["auto", "manual", "none"] {
            let book = try LayoutBook(["<div lang='en-US' style='hyphens:\(css)'><p>typography</p></div>"])
            let chapter = try book.chapter(at: 0)
            var appearance = LayoutAppearance()
            appearance.justify = true
            let typography = try EBookTypography(chapter: chapter, stylesheet: EBookCSS(chapter: chapter, publication: book),
                                                appearance: appearance, publication: book)
            let paragraph = try XCTUnwrap(typography.attributed.attribute(.ebookHBParagraph, at: 0,
                                                                         effectiveRange: nil) as? EBookHBParagraph)
            switch paragraph.style.hyphenation {
            case .automatic(let language):
                XCTAssertEqual(css, "auto")
                XCTAssertEqual(language, "en-US")
            case .manual: XCTAssertEqual(css, "manual")
            case .disabled: XCTAssertEqual(css, "none")
            }
        }
    }

    func testReflowJustificationAndLastLine() throws {
        func rows(_ css: String, _ text: String, justify: Bool? = nil, width: Double = 180) throws
            -> [(x: Double, width: Double)] {
            let book = try LayoutBook(["<div style='font-size:16px;\(css)'><p>\(text)</p></div>"])
            let chapter = try book.chapter(at: 0)
            var settings = LayoutAppearance()
            settings.justify = justify
            let typography = try EBookTypography(chapter: chapter, stylesheet: EBookCSS(chapter: chapter, publication: book),
                                                appearance: settings, publication: book)
            let hb = try typography.hbText(typography.attributed, chapter: chapter, mode: .horizontal)
            let frame = Rect2D(origin: .zero, size: .init(width: width, height: 500))
            return try hb.frame(0..<typography.attributed.length, in: frame, mode: .horizontal, exclusions: [])
                .map { ($0.origin.x, $0.advance) }
        }
        let english = try rows("hyphens:manual", "One two three four five six seven eight nine ten", justify: true)
        XCTAssertGreaterThan(english.count, 1)
        XCTAssertEqual(english[0].width, 180, accuracy: 0.01)
        XCTAssertEqual(english.last?.x, 0)
        XCTAssertLessThan(try XCTUnwrap(english.last).width, 180)
        let chinese = try rows("text-align:justify", "一二三四五六，七八九十。春天来了。", width: 130)
        XCTAssertGreaterThan(chinese.count, 1)
        XCTAssertEqual(chinese[0].width, 130, accuracy: 0.01)
        let natural = try rows("", "天地，玄")[0].width
        let tight = try rows("text-align:justify", "天地，玄", width: natural - 1)
        XCTAssertEqual(tight.count, 1)
        XCTAssertEqual(tight[0].width, natural - 1, accuracy: 0.01)
        let disabled = try rows("text-align:justify", "One two three four five six seven eight nine ten", justify: false)
        XCTAssertLessThan(disabled[0].width, 180)
        let center = try rows("text-align:justify;text-align-last:center", "short line")[0]
        XCTAssertEqual(center.x * 2 + center.width, 180, accuracy: 0.01)
        let end = try rows("text-align-last:right", "short line", justify: true)[0]
        XCTAssertEqual(end.x + end.width, 180, accuracy: 0.01)
        XCTAssertEqual(try rows("text-align-last:justify", "short line")[0].width, 180, accuracy: 0.01)
        var settings = LayoutAppearance()
        settings.justify = true
        XCTAssertEqual(try JSONDecoder().decode(LayoutAppearance.self, from: JSONEncoder().encode(settings)).justify, true)
        settings.restorePublicationTypography()
        XCTAssertNil(settings.justify)
    }

    func testReflowTrackingAndKerning() throws {
        func measure(_ css: String) throws -> Double {
            let book = try LayoutBook(["<p style='font-family:Arial;font-size:40px;\(css)'><span>AVAV</span></p>"])
            let chapter = try book.chapter(at: 0)
            let typography = try EBookTypography(chapter: chapter, stylesheet: EBookCSS(chapter: chapter, publication: book),
                                                appearance: .init(), publication: book)
            let hb = try typography.hbText(typography.attributed, chapter: chapter, mode: .horizontal)
            return try hb.measure(0..<4, extent: 500).width
        }
        let natural = try measure("font-kerning:normal")
        let loose = try measure("font-kerning:none")
        XCTAssertGreaterThan(loose, natural)
        XCTAssertEqual(try measure("letter-spacing:0px"), natural, accuracy: 0.01)
        XCTAssertEqual(try measure("letter-spacing:0.05em"), natural + 8, accuracy: 0.01)
        XCTAssertEqual(try measure("letter-spacing:-1px;font-kerning:none"), loose - 4, accuracy: 0.01)
        XCTAssertEqual(try measure("font-kerning:none;font-feature-settings:&quot;kern&quot; 1"), natural, accuracy: 0.01)
    }

    func testReflowInheritedLineHeights() throws {
        for (value, expected) in [("1.5", 30.0), ("150%", 24.0), ("1.5em", 24.0), ("32px", 32.0)] {
            let book = try LayoutBook(["""
            <div style="font-size:16px;line-height:\(value)">
              <p style="font-size:20px;white-space:pre">Line A\nLine B</p>
            </div>
            """])
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                configuration: .init(viewport: .init(width: 450, height: 720), appearance: .init()))
            let lines = try XCTUnwrap(layout.pages.first?.columns.first).lines
            guard lines.count == 2 else { return XCTFail("Unexpected line count for \(value)") }
            XCTAssertEqual(lines[1].baseline.y - lines[0].baseline.y, expected, accuracy: 0.05, value)
        }
    }

    func testReflowLineStrutAndBreaks() throws {
        let book = try LayoutBook(["<p style='font-size:20px;line-height:2;text-indent:12px'>A<br/><small>B</small><br/>C</p>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 420, height: 640), appearance: .init()))
        let lines = try XCTUnwrap(layout.pages.first?.columns.first).lines
        guard lines.count == 3 else { return XCTFail("Expected three lines") }
        XCTAssertEqual(lines[0].baseline.x - lines[1].baseline.x, 12, accuracy: 0.1)
        XCTAssertEqual(lines[1].baseline.y - lines[0].baseline.y, 40, accuracy: 0.1)
        XCTAssertEqual(lines[2].baseline.y - lines[1].baseline.y, 40, accuracy: 0.1)
    }

    func testReflowInlineBaselineAlignment() throws {
        let book = try LayoutBook(["""
        <p style="font-size:20px;line-height:30px">a<span style="vertical-align:20%">b<em>c</em></span><span style="vertical-align:-3px">d</span><sup>e</sup><sub>f</sub>g</p>
        """])
        let chapter = try book.chapter(at: 0)
        let typography = try EBookTypography(chapter: chapter, stylesheet: EBookCSS(chapter: chapter, publication: book),
                                            appearance: .init(), publication: book)
        let hb = try typography.hbText(typography.attributed, chapter: chapter, mode: .horizontal)
        let line = try XCTUnwrap(hb.setter(0..<typography.attributed.length, extent: 400).lines.first)
        func rise(_ offset: Int) throws -> Double {
            try XCTUnwrap(line.fragments.first { $0.range.bounds.contains(offset) }).style.baselineOffset
        }
        XCTAssertEqual(try rise(0), 0)
        XCTAssertEqual(try rise(1), 6, accuracy: 0.01)
        XCTAssertEqual(try rise(2), 6, accuracy: 0.01)
        XCTAssertEqual(try rise(3), -3, accuracy: 0.01)
        XCTAssertGreaterThan(try rise(4), 0)
        XCTAssertLessThan(try rise(5), 0)
        XCTAssertEqual(try rise(6), 0)
    }

    func testReflowFirstChildTopMargin() throws {
        for (rule, expected) in [("", 20.0), ("padding-top:4px", 8.0), ("border-top:1px solid", 8.0)] {
            let book = try LayoutBook(["""
            <div style="background-color:red;margin-top:8px;height:140px;\(rule)">
                <p style="margin-top:20px">Heading</p>
            </div>
            """])
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                configuration: .init(viewport: .init(width: 450, height: 720), appearance: .init()))
            let column = try XCTUnwrap(layout.pages.first?.columns.first)
            let box = try XCTUnwrap(layout.flowBoxFragments(onPage: 0).first)
            XCTAssertEqual(box.rect.minY - column.bounds.minY, expected, accuracy: 0.1, rule)
        }
    }

    func testReflowTableReservesFullWidthForBoxedFormula() throws {
        let book = try LayoutBook(["""
        <table border="1"><tr><td style="padding: 12px">
        <p><math xmlns="http://www.w3.org/1998/Math/MathML">
          <mi>S</mi><mo>=</mo><mfenced open="{" close="}" separators=""><mrow>
            <mfenced><mrow><mo>−</mo><mn>1</mn><mo>−</mo><mn>2</mn><mi>a</mi><mo>+</mo><mn>3</mn><mi>b</mi></mrow>
              <mrow><mn>4</mn><mo>+</mo><mi>a</mi><mo>−</mo><mn>2</mn><mi>b</mi></mrow><mi>a</mi><mi>b</mi>
            </mfenced><mo>|</mo><mi>a</mi><mo>∈</mo><mi>ℂ</mi><mo>,</mo><mi>b</mi><mo>∈</mo><mi>ℂ</mi>
          </mrow></mfenced>
        </math></p>
        </td></tr></table>
        """])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 620, height: 580),
                                 appearance: .init(columns: .single)))
        let table = try XCTUnwrap(layout.pages.first?.inlineTables.first)
        let cell = try XCTUnwrap(table.fragment.cells.first)
        let line = try XCTUnwrap(cell.lines.first)
        XCTAssertGreaterThan(line.bounds.width, 260)
        XCTAssertGreaterThanOrEqual(cell.rect.maxX - line.bounds.maxX, 11.99)
    }

    func testReflowTableCellPadding() throws {
        let book = try LayoutBook(["""
        <style>td {padding: 3px 11px 5px 17px} .flush {padding:0}</style>
        <table><tr><td>left</td><td class="flush">flush</td></tr>
        <tr><td style="text-align:right">right</td><td style="padding-left:2pt">points</td></tr></table>
        """])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 450, height: 720), appearance: .init()))
        let tables = layout.pages.flatMap { $0.inlineTables + [$0.table].compactMap { $0 } }
        let cells = try XCTUnwrap(tables.first).fragment.cells
        guard cells.count == 4 else { return XCTFail("Expected four cells") }
        let lines = try cells.map { try XCTUnwrap($0.lines.first) }
        XCTAssertEqual(lines[0].baseline.x - cells[0].rect.minX, 17, accuracy: 0.1)
        XCTAssertEqual(lines[0].bounds.minY - cells[0].rect.minY, 3, accuracy: 0.1)
        XCTAssertEqual(lines[1].baseline.x - cells[1].rect.minX, 0, accuracy: 0.1)
        XCTAssertEqual(cells[2].rect.maxX - lines[2].bounds.maxX, 11, accuracy: 0.1)
        XCTAssertEqual(lines[3].baseline.x - cells[3].rect.minX, 8.0 / 3, accuracy: 0.1)
    }

    private func borderCount(_ table: EBookTableLayout.Fragment, layout: EBookLayout) -> Int {
        var count = 0
        layout.tableGridPaints(table, visible: .init(x: 0, y: 0, width: table.width, height: table.height)) {
            if case .border = $0 { count += 1 }
        }
        return count
    }

    @MainActor
    func testPBRT4ChapterOpeningAndCode() throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_PBRT4_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_PBRT4_FIXTURE to the fourth edition EPUB")
        }
        let book = try FileLayoutBook(source: .archive(Archive(file: URL(fileURLWithPath: path))),
                                      paths: ["OEBPS/part001.xhtml", "OEBPS/chapter001.xhtml"])
        // Match the reference's 1692-pixel content width at 2x, excluding reader chrome.
        let config = EBookLayout.Configuration(viewport: .init(width: 910, height: 1244), appearance: .init(columns: .single))
        let part = try book.chapter(at: 0)
        let opening = try EBookLayout(package: book, chapter: part, configuration: config)
        let box = try XCTUnwrap(opening.flowBoxFragments(onPage: 0).first)
        XCTAssertEqual(box.rect.width, 846, accuracy: 0.1)
        XCTAssertEqual(box.rect.height, 600, accuracy: 0.1)
        let style = try EBookTypography(chapter: part, stylesheet: EBookCSS(chapter: part, publication: book),
                                        appearance: config.appearance, publication: book)
        let title = try XCTUnwrap(Range((part.text.string as NSString).range(of: "CHAPTER ONE"))?.lowerBound)
        let font = try XCTUnwrap(style.attributed.attribute(.ebookHBFont, at: title, effectiveRange: nil) as? EBookHBFont)
        XCTAssertEqual(font.size, 36, accuracy: 0.1)
        let metrics = try XCTUnwrap(font.metrics)
        let heading = try XCTUnwrap(opening.pages.first?.columns.first?.lines.first {
            $0.bounds.minY >= box.rect.minY - 0.1 && $0.bounds.width > 10
        })
        let hb = try style.hbText(style.attributed, chapter: part, mode: .horizontal)
        let advance = try hb.measure(title..<(title + 11), extent: 846).width
        let leaf = EBookLayout.Configuration(viewport: .init(width: 625, height: 911), appearance: .init(columns: .single))
        let landscape = try EBookLayout(package: book, chapter: part, configuration: leaf)
        XCTAssertEqual(landscape.pages.count, 1)
        let panel = try XCTUnwrap(landscape.flowBoxFragments(onPage: 0).first)
        XCTAssertEqual(panel.rect.width, 561, accuracy: 0.1)
        XCTAssertEqual(panel.rect.height, 600, accuracy: 1)
        XCTAssertEqual(panel.rect.maxY, 879, accuracy: 1)
        let compact = try EBookLayout(package: book, chapter: part, configuration:
            .init(viewport: .init(width: 625, height: 850), appearance: .init(columns: .single)))
        XCTAssertEqual(compact.pages.count, 1)
        XCTAssertNotNil(try EBookTextPageSnapshot(.init(layout: compact, index: 0), pixelsPerPoint: 2))
        let clipped = try XCTUnwrap(compact.flowBoxFragments(onPage: 0).first)
        XCTAssertEqual(clipped.rect.minY, panel.rect.minY, accuracy: 0.1)
        XCTAssertEqual(clipped.rect.maxY, 818, accuracy: 0.1)
        // 7,833 design units plus one synthetic bold advance per spacing glyph.
        XCTAssertEqual(advance, 292.988, accuracy: 0.2)
        let expected = (metrics.ascent + metrics.leading / 2) * font.size
        XCTAssertEqual(heading.baseline.y - box.rect.minY, expected, accuracy: 0.15)
        let chapter = try book.chapter(at: 1)
        let layout = try EBookLayout(package: book, chapter: chapter, configuration: config)
        func x(_ word: String) throws -> Double { try originX(word, chapter: chapter, layout: layout) }
        XCTAssertEqual(try x("// Initialize") - x("void InitGlobals() {"), 32, accuracy: 0.2)
        XCTAssertEqual(try x("if (x < y)") - x("void complexFunc("), 32, accuracy: 0.2)
        XCTAssertEqual(try x("〈Swap") - x("if (x < y)"), 24, accuracy: 0.2)
        let tables = layout.pages.flatMap { $0.inlineTables + [$0.table].compactMap { $0 } }
        let source = chapter.text.string as NSString
        let table = try XCTUnwrap(tables.first {
            source.substring(with: NSRange($0.fragment.source)).contains("dielectric = true;")
        }).fragment
        let equation = source.range(of: "x2 + y2 + z2 − r2 = 0")
        let range = try XCTUnwrap(Range(equation))
        let formulaPage = try XCTUnwrap(layout.pageIndex(forLogicalOffset: range.lowerBound))
        let body = try EBookTypography(chapter: chapter, stylesheet: EBookCSS(chapter: chapter, publication: book),
                                       appearance: config.appearance, publication: book)
        let text = try body.hbText(body.attributed, chapter: chapter, mode: .horizontal)
        let row = try XCTUnwrap(text.setter(range, extent: 846).lines.first)
        for index in range where source.character(at: index) == 0x32 {
            let exponent = try XCTUnwrap(row.fragments.first { $0.range.bounds.contains(index) })
            let variable = try XCTUnwrap(row.fragments.first { $0.range.bounds.contains(index - 1) })
            let digitRun = row.blob.runs[try XCTUnwrap(exponent.runIndex)]
            let baseRun = row.blob.runs[try XCTUnwrap(variable.runIndex)]
            XCTAssertLessThan(digitRun.fontSize, baseRun.fontSize)
            XCTAssertLessThan(try XCTUnwrap(digitRun.glyphs.first).position.y,
                              try XCTUnwrap(baseRun.glyphs.first).position.y - baseRun.fontSize * 0.25)
        }
        let code = table.source.lowerBound
        XCTAssertEqual(borderCount(table, layout: layout), 0)
        let firstCell = try XCTUnwrap(table.cells.first)
        let lines = firstCell.lines
        XCTAssertEqual(try XCTUnwrap(lines.first).baseline.x - firstCell.rect.minX, 8.0 / 3, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(lines.last).baseline.x - XCTUnwrap(lines.first).baseline.x, 16 * 4 / 3, accuracy: 0.2)
        #if os(macOS)
        if let output = ProcessInfo.processInfo.environment["EBOOK_PBRT4_PREVIEW"] {
            let page = try XCTUnwrap(layout.pageIndex(forLogicalOffset: code))
            let nested = try XCTUnwrap(layout.pageIndex(forLogicalOffset: source.range(of: "〈Swap").location))
            var samples = [("opening", opening, 0), ("code", layout, page), ("equation", layout, formulaPage)]
            if nested != page { samples.append(("nested", layout, nested)) }
            for (name, document, index) in samples {
                let snapshot = try XCTUnwrap(EBookTextPageSnapshot(.init(layout: document, index: index)))
                let image = try SystemPageRenderer().render(snapshot)
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
            }
        }
        #endif
    }


    #if FIXED_PAGE_QA
    @MainActor private var reviewCapture: ReviewCapture?
    #endif
    func testReaderChineseFontFamilies() {
        for (style, aliases) in [
            ("Sans", ["思源黑体", "Source Han Sans SC", "sans-serif"]),
            ("Serif", ["宋体", "SimSun", "思源宋体", "Source Han Serif SC", "serif"]),
            ("Mono", ["思源等宽", "Source Han Mono SC", "monospace"])
        ] {
            for alias in aliases {
                XCTAssertTrue(EBookTypography.fontFamilies(for: alias).contains("Source Han \(style) SC"), alias)
            }
        }
        for (alias, family) in [("STKai", "Kaiti"), ("楷体", "Kaiti"), ("楷體", "Kaiti"),
                                ("MYing Hei S", "Heiti"), ("黑体", "Heiti"), ("黑體", "Heiti")] {
            XCTAssertEqual(EBookTypography.fontFamilies(for: alias, traditionalChinese: false), [family + " SC"])
            XCTAssertEqual(EBookTypography.fontFamilies(for: alias, traditionalChinese: true), [family + " TC"])
        }
        XCTAssertEqual(EBookTypography.fontFamilies(for: "楷體"), ["Kaiti TC"])
        XCTAssertEqual(EBookTypography.fontFamilies(for: "Heiti SC", traditionalChinese: true), ["Heiti SC"])
        XCTAssertEqual(EBookTypography.fontFamilies(for: "Kaiti TC", traditionalChinese: false), ["Kaiti TC"])
        XCTAssertEqual(EBookTypography.traditionalChinese(for: "zh-Hant-HK"), true)
        XCTAssertEqual(EBookTypography.traditionalChinese(for: "zh-Hans-TW"), false)
        XCTAssertNil(EBookTypography.traditionalChinese(for: "ja"))
        XCTAssertEqual(EBookTypography.fontFamilies(for: "Publication Face"), ["Publication Face"])
    }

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
        var config = EBookLayout.Configuration(viewport: .init(width: 960, height: 640),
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
            configuration: .init(viewport: .init(width: 390, height: 640), appearance: .init()), imageDimensions: [:])
        let column = try XCTUnwrap(layout.pages.first?.columns.first)
        XCTAssertGreaterThan(column.lines.count, 1)
        XCTAssertEqual(column.lines[0].baseline.x, column.bounds.minX, accuracy: 0.5)
        XCTAssertGreaterThan(column.lines[1].baseline.x, column.lines[0].baseline.x + 10)
        let letter = try XCTUnwrap(layout.selectionRects(for: 0..<1, onPage: 0).first)
        XCTAssertGreaterThanOrEqual(letter.minX, column.bounds.minX - 0.5)
    }

    func testEffortlessEnglishAuthoredPageBreakAndContents() throws {
        try checkEffortlessEnglishAuthoredPageBreakAndContents()
    }

    private func checkEffortlessEnglishAuthoredPageBreakAndContents() throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_EFFORTLESS_ENGLISH_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_EFFORTLESS_ENGLISH_FIXTURE to the original EPUB")
        }
        let book = FileLayoutBook(source: .archive(try Archive(file: URL(fileURLWithPath: path))),
                                     paths: ["text/part0000.html", "text/part0001.html"])
        for columns in [LayoutAppearance.Columns.single, .double] {
            let config = EBookLayout.Configuration(viewport: .init(width: 1100, height: 760),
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

    func testWrappedImagesKeepTheirCenteredParagraphs() throws {
        let art = """
          <svg xmlns="http://www.w3.org/2000/svg" width="100" height="50">
            <rect width="100" height="50" fill="blue"/>
          </svg>
          """
        let book = try LayoutBook(["""
            <p>Before.</p>
            <p style="text-align:center"><span><img src="art.svg" alt="One"/></span></p>
            <p style="text-align:center"><a href="#target"><span><img src="art.svg" alt="Two"/></span></a></p>
            <p style="text-align:center"><span><img src="art.svg" alt="Pair left"/><img src="art.svg" alt="Pair right"/></span></p>
            <p>After.</p>
            """], images: ["art.svg": Data(art.utf8)])
        let chapter = try book.chapter(at: 0)
        let size = CGSize(width: 460, height: 540)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: size.bookSize, appearance: .init(columns: .single)), imageDimensions: [:])
        XCTAssertEqual(layout.pages.count, 1)
        let bounds = try XCTUnwrap(layout.pages.first?.columns.first?.bounds)
        let images = layout.accessibilityBlocks(onPage: 0, in: .init(origin: .zero, size: size.bookSize)).filter(\.isImage)
        XCTAssertEqual(images.map(\.label), ["One", "Two", "Pair left", "Pair right"])
        guard images.count == 4 else { return }
        for image in images.prefix(2) {
            XCTAssertEqual(image.frame.midX, bounds.midX, accuracy: 1)
        }
        XCTAssertLessThanOrEqual(images[0].frame.maxY, images[1].frame.minY)
        XCTAssertLessThanOrEqual(images[1].frame.maxY, images[2].frame.minY)
        XCTAssertEqual(images[2].frame.minY, images[3].frame.minY, accuracy: 1)
        XCTAssertEqual(images[2].frame.union(images[3].frame).midX, bounds.midX, accuracy: 1)
        let source = chapter.text.string as NSString
        let before = try XCTUnwrap(layout.selectionRects(for: 0..<1, onPage: 0).first)
        let afterOffset = source.range(of: "After.").location
        XCTAssertNotEqual(afterOffset, NSNotFound)
        guard afterOffset != NSNotFound else { return }
        let after = try XCTUnwrap(layout.selectionRects(for: afterOffset..<(afterOffset + 1), onPage: 0).first)
        XCTAssertLessThanOrEqual(before.maxY, images[0].frame.minY)
        XCTAssertLessThanOrEqual(images[3].frame.maxY, after.minY)
    }

    func testEffortlessEnglishChapterOneIllustrationLines() throws {
        try checkEffortlessEnglishChapterOneIllustrationLines()
    }

    private func checkEffortlessEnglishChapterOneIllustrationLines() throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_EFFORTLESS_ENGLISH_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_EFFORTLESS_ENGLISH_FIXTURE to the original EPUB")
        }
        let book = FileLayoutBook(source: .archive(try Archive(file: URL(fileURLWithPath: path))),
                                  paths: ["text/part0002.html"])
        let chapter = try book.chapter(at: 0)
        let images = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        // Leave room for both drawings and their neighboring paragraphs.
        let size = CGSize(width: 1100, height: 3000)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: size.bookSize, appearance: .init(columns: .single)), imageDimensions: images)
        let column = try XCTUnwrap(layout.pages.first?.columns.first?.bounds)
        let excerpt = chapter.text.string as NSString
        let visible = layout.accessibilityBlocks(onPage: 0, in: .init(origin: .zero, size: size.bookSize))
        let ink = CharacterSet.whitespacesAndNewlines.inverted
        var frames: [CGRect] = []
        for name in ["00003.jpeg", "00004.jpeg"] {
            let element = try XCTUnwrap(chapter.elements.first { $0.image?.path.hasSuffix("/" + name) == true })
            let graphic = try XCTUnwrap(visible.first { $0.id == .image(element.path) })
            XCTAssertEqual(graphic.frame.midX, column.midX, accuracy: 1, name)
            let offset = element.range.lowerBound
            let preceding = excerpt.rangeOfCharacter(from: ink, options: .backwards, range: NSRange(0..<offset))
            let following = excerpt.rangeOfCharacter(from: ink, range: NSRange(offset..<excerpt.length))
            XCTAssertNotEqual(preceding.location, NSNotFound, name)
            XCTAssertNotEqual(following.location, NSNotFound, name)
            guard preceding.location != NSNotFound, following.location != NSNotFound else { return }
            let before = try XCTUnwrap(layout.selectionRects(for: preceding.location..<NSMaxRange(preceding), onPage: 0).first)
            let after = try XCTUnwrap(layout.selectionRects(for: following.location..<NSMaxRange(following), onPage: 0).first)
            XCTAssertLessThanOrEqual(before.maxY, graphic.frame.minY + 1, name)
            XCTAssertLessThanOrEqual(graphic.frame.maxY, after.minY + 1, name)
            frames.append(graphic.frame.platformRect)
        }
        XCTAssertLessThan(frames[0].maxY, frames[1].minY)
    }

    func testEffortlessEnglishCalloutContinuesAcrossPages() throws {
        try checkEffortlessEnglishCalloutContinuesAcrossPages()
    }

    private func checkEffortlessEnglishCalloutContinuesAcrossPages() throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_EFFORTLESS_ENGLISH_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_EFFORTLESS_ENGLISH_FIXTURE to the original EPUB")
        }
        let book = FileLayoutBook(source: .archive(try Archive(file: URL(fileURLWithPath: path))),
                                  paths: ["text/part0002.html"])
        let chapter = try book.chapter(at: 0)
        let size = CGSize(width: 440, height: 420)
        let appearance = LayoutAppearance(theme: .paper, columns: .single)
        let css = EBookCSS(chapter: chapter, publication: book, viewport: .init(width: size.width, height: size.height))
        let callout = try XCTUnwrap(chapter.elements.first { $0.attributes["class"] == "magglassbg" })
        let title = try XCTUnwrap(chapter.elements.first { $0.attributes["class"] == "boxtitle" })
        let typography = try EBookTypography(chapter: chapter, stylesheet: css, appearance: appearance, publication: book)
        let source = chapter.text.string as NSString
        let needle = "Not \"lazy\" English"
        let titleRange = source.range(of: needle, range: NSRange(title.range))
        XCTAssertNotEqual(titleRange.location, NSNotFound)
        guard titleRange.location != NSNotFound else { return }
        XCTAssertEqual(typography.attributed.attribute(EBookTypography.uppercaseText,
                                                        at: titleRange.location, effectiveRange: nil) as? Bool, true)

        let dimensions = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        let layout = try EBookLayout(package: book, chapter: chapter, configuration: .init(viewport: size.bookSize, appearance: appearance),
                                     imageDimensions: dimensions)
        let pages = layout.pages.indices.filter { !layout.flowBoxFragments(onPage: $0).isEmpty }
        XCTAssertGreaterThan(pages.count, 2)
        let head = try XCTUnwrap(pages.first)
        let tail = try XCTUnwrap(pages.last)
        let opening = try XCTUnwrap(layout.flowBoxFragments(onPage: head).first)
        XCTAssertEqual(opening.borders[.top]?.width, 20)
        XCTAssertEqual(opening.borders[.top]?.color, EBookCSSColor.resolve("#000"))
        XCTAssertNil(opening.borders[.bottom])
        XCTAssertEqual(opening.background, EBookCSSColor.resolve("#ccc"))
        let closing = try XCTUnwrap(layout.flowBoxFragments(onPage: tail).last)
        XCTAssertNil(closing.borders[.top])
        XCTAssertEqual(closing.borders[.bottom]?.width, 20)
        for page in pages.dropFirst().dropLast() {
            let fragment = try XCTUnwrap(layout.flowBoxFragments(onPage: page).first)
            let bounds = try XCTUnwrap(layout.pages[page].columns.first?.bounds)
            XCTAssertEqual(fragment.background, opening.background)
            XCTAssertTrue(fragment.borders.isEmpty)
            XCTAssertEqual(fragment.rect.minY, bounds.minY, accuracy: 0.5)
            XCTAssertEqual(fragment.rect.maxY, bounds.maxY, accuracy: 0.5)
        }

        func assertPixel(on page: Int, x: CGFloat, y: CGFloat, gray: UInt8) throws {
            let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            SystemPageRenderer().draw(EBookNativePage(layout: layout, index: page), in: context)
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            let offset = Int(y) * context.bytesPerRow + Int(x) * 4
            for channel in 0..<3 {
                XCTAssertEqual(Int(pixels[offset + channel]), Int(gray), accuracy: 1)
            }
        }
        try assertPixel(on: head, x: opening.rect.minX + 3, y: opening.rect.minY + 10, gray: 0)
        try assertPixel(on: tail, x: closing.rect.minX + 3, y: closing.rect.maxY - 10, gray: 0)
        let middle = try XCTUnwrap(pages.dropFirst().dropLast().first)
        let middleBox = try XCTUnwrap(layout.flowBoxFragments(onPage: middle).first)
        try assertPixel(on: middle, x: middleBox.rect.minX + 3, y: middleBox.rect.minY + 3, gray: 204)
        try assertPixel(on: middle, x: middleBox.rect.minX + 3, y: middleBox.rect.maxY - 3, gray: 204)

        let titlePage = try XCTUnwrap(layout.pageIndex(forLogicalOffset: titleRange.location))
        let titleRects = layout.selectionRects(for: titleRange.location..<NSMaxRange(titleRange), onPage: titlePage)
        let titleBounds = titleRects.reduce(CGRect.null) { $0.union($1.platformRect) }
        let titleBox = try XCTUnwrap(layout.flowBoxFragments(onPage: titlePage).first)
        XCTAssertEqual(titleBounds.midX, titleBox.rect.midX, accuracy: 1)
        // The original decorative image has an empty alt, so inspect its actual hit target.
        let magnifier = (head...titlePage).lazy.flatMap { page in
            layout.pages[page].columns.flatMap { column in
                column.lines.compactMap { line in
                    guard page < titlePage || line.bounds.maxY <= titleBounds.minY + 1 else { return nil as EBookLayout.ImagePreview? }
                    return layout.imagePreview(at: .init(x: titleBox.rect.midX, y: line.bounds.midY), onPage: page)
                }
            }
        }.first { $0.reference.path.hasSuffix("/00005.jpeg") }
        XCTAssertNotNil(magnifier, "The magnifying glass should share the title's centerline.")
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        var mediaBox = CGRect(origin: .zero, size: size)
        let pdf = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        pdf.beginPDFPage(nil)
        pdf.translateBy(x: 0, y: size.height)
        pdf.scaleBy(x: 1, y: -1)
        SystemPageRenderer().draw(EBookNativePage(layout: layout, index: titlePage), in: pdf)
        pdf.endPDFPage()
        pdf.closePDF()
        let renderedText = try XCTUnwrap(PDFDocument(data: data as Data)?.page(at: 0)?.string)
        XCTAssertTrue(renderedText.contains(needle.uppercased()))
        XCTAssertTrue(layout.visibleText(onPage: titlePage).contains(needle))

        let paragraph = try XCTUnwrap(chapter.elements.first {
            $0.attributes["class"] == "boxtext" && $0.path.starts(with: callout.path)
        })
        let textPage = try XCTUnwrap(layout.pageIndex(forLogicalOffset: paragraph.range.lowerBound))
        let paragraphBox = try XCTUnwrap(layout.flowBoxFragments(onPage: textPage).first)
        let text = layout.selectionRects(for: paragraph.range, onPage: textPage)
        XCTAssertFalse(text.isEmpty)
        for line in text {
            XCTAssertGreaterThanOrEqual(line.minX + 0.5, paragraphBox.rect.minX + 8)
            XCTAssertLessThanOrEqual(line.maxX - 0.5, paragraphBox.rect.maxX - 8)
        }
    }

    func testEffortlessEnglishRotationLocatesAnchorInNaturalPages() throws {
        try checkEffortlessEnglishRotationLocatesAnchorInNaturalPages()
    }

    private func checkEffortlessEnglishRotationLocatesAnchorInNaturalPages() throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_EFFORTLESS_ENGLISH_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_EFFORTLESS_ENGLISH_FIXTURE to the original EPUB")
        }
        let book = FileLayoutBook(source: .archive(try Archive(file: URL(fileURLWithPath: path))),
                                  paths: ["text/part0002.html"])
        let chapter = try book.chapter(at: 0)
        let source = chapter.text.string as NSString
        let passage = source.range(of: "Over the next several chapters")
        XCTAssertNotEqual(passage.location, NSNotFound)
        guard passage.location != NSNotFound else { return }
        let word = source.range(of: "English", range: NSRange(NSMaxRange(passage)..<source.length))
        XCTAssertNotEqual(word.location, NSNotFound)
        guard word.location != NSNotFound else { return }
        // The previous rotation path treated this position after "En" as a page break.
        let anchor = word.location + 2
        let dimensions = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        for viewport in [CGSize(width: 1376, height: 1032), CGSize(width: 1032, height: 1376)] {
            let layout = try EBookLayout(package: book, chapter: chapter,
                configuration: .init(viewport: viewport.bookSize, appearance: .init(columns: .double), singleColumnInPortrait: true),
                imageDimensions: dimensions)
            let page = try XCTUnwrap(layout.pageIndex(forLogicalOffset: anchor))
            let range = try XCTUnwrap(layout.logicalRange(onPage: page))
            XCTAssertTrue(range.contains(word.location))
            XCTAssertTrue(range.contains(NSMaxRange(word) - 1))
            XCTAssertTrue(layout.hasReadingAnchor(at: anchor, onPage: page))
        }
    }

    func testHangingBulletAlignsWithWrappedTextInsideAuthoredMargins() throws {
        let body = String(repeating: "Several words of text wrap onto another line. ", count: 3)
        let book = try LayoutBook(["<ul style='margin-left:1em;padding-left:1em'><li style='text-align:left'>\(body)</li></ul>"])
        let chapter = book.chapters[0]
        let item = try XCTUnwrap(chapter.elements.first { $0.name == "li" })
        for scale in [100, 125] {
            let layout = try EBookLayout(package: book, chapter: chapter,
                configuration: .init(viewport: .init(width: 460, height: 960),
                                     appearance: .init(textSize: scale, columns: .single)))
            let column = try XCTUnwrap(layout.pages.first?.columns.first)
            let lines = layout.selectionRects(for: item.range, onPage: 0)
            let first = try XCTUnwrap(lines.first)
            XCTAssertGreaterThan(lines.count, 1)
            XCTAssertGreaterThan(first.minX, column.bounds.minX + 20)
            for line in lines.dropFirst() { XCTAssertEqual(line.minX, first.minX, accuracy: 0.01) }
        }
    }

    func testEffortlessEnglishChapterFourBulletList() throws {
        try checkEffortlessEnglishChapterFourBulletList()
    }

    private func checkEffortlessEnglishChapterFourBulletList() throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_EFFORTLESS_ENGLISH_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_EFFORTLESS_ENGLISH_FIXTURE to the original EPUB")
        }
        let book = FileLayoutBook(source: .archive(try Archive(file: URL(fileURLWithPath: path))),
                                  paths: ["text/part0005.html"])
        let chapter = try book.chapter(at: 0)
        let list = try XCTUnwrap(chapter.elements.first { $0.name == "ul" })
        let items = chapter.elements.filter { $0.name == "li" && Array($0.path.dropLast()) == list.path }
        XCTAssertEqual(items.count, 11)
        let size = CGSize(width: 440, height: 3200)
        let css = EBookCSS(chapter: chapter, publication: book, viewport: .init(width: size.width, height: size.height))
        let typography = try EBookTypography(chapter: chapter, stylesheet: css, appearance: .init(), publication: book)
        XCTAssertEqual(items.compactMap { typography.listMarkers[$0.path] }, Array(repeating: "•", count: items.count))
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: size.bookSize, appearance: .init(columns: .single)), imageDimensions: [:])
        let column = try XCTUnwrap(layout.pages.first?.columns.first)
        var itemTop: CGFloat = 0
        var bodyIndent: CGFloat?
        for item in items {
            let start = item.range.lowerBound
            let first = try XCTUnwrap(layout.selectionRects(for: start..<(start + 1), onPage: 0).first)
            XCTAssertGreaterThan(first.minY, itemTop)
            itemTop = first.minY
            XCTAssertGreaterThan(first.minX, column.bounds.minX + 8)
            if let bodyIndent { XCTAssertEqual(first.minX, bodyIndent, accuracy: 1) }
            bodyIndent = first.minX
        }
        let longItem = try XCTUnwrap(items.dropFirst(8).first)
        let wrapped = layout.selectionRects(for: longItem.range, onPage: 0)
        XCTAssertGreaterThan(wrapped.count, 1)
        let start = try XCTUnwrap(bodyIndent)
        for line in wrapped { XCTAssertEqual(line.minX, start, accuracy: 1) }
        XCTAssertFalse(layout.visibleText(onPage: 0).contains("•"))
    }

    @MainActor
    func testMoneyPageTurns() async throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_WHERE_MONEY_IS_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_WHERE_MONEY_IS_FIXTURE to the unpacked EPUB directory")
        }
        let window = EBookMetalSurface()
        for name in ["ch01", "ch03", "intro", "index"] {
            let book = FileLayoutBook(source: .directory(URL(fileURLWithPath: path)),
                                      paths: ["e9781982185169/xhtml/\(name).xhtml"])
            let start = CACurrentMediaTime()
            let chapter = try book.chapter(at: 0)
            let dimensions = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
            let parsed = CACurrentMediaTime()
            let layout = try EBookLayout(package: book, chapter: chapter,
                configuration: .init(viewport: .init(width: 900, height: 800),
                                     appearance: .init(columns: .single)), imageDimensions: dimensions)
            let ready = CACurrentMediaTime()
            print("Money \(name) parse=\((parsed-start)*1000) layout=\((ready-parsed)*1000) pages=\(layout.pages.count)")
            XCTAssertGreaterThan(layout.pages.count, 3)
            if ProcessInfo.processInfo.environment["EBOOK_TRACE_LINES"] == "1" {
                for (page, leaf) in layout.pages.enumerated() {
                    for line in leaf.columns.flatMap(\.lines) {
                        print("MoneyLine \(name) \(page) \(line.layoutRange) \(line.baseline) \(line.bounds)")
                    }
                }
            }
            for index in [1, 2, 3, 2, 1] {
                let turn = CACurrentMediaTime()
                let page = EBookNativePage(layout: layout, index: index)
                let snapshot = try XCTUnwrap(EBookTextPageSnapshot(page, pixelsPerPoint: 2))
                let captured = CACurrentMediaTime()
                let raster = try await window.displayFrame(.page(snapshot))
                let drawn = CACurrentMediaTime()
                let image = try raster.systemImage()
                let shown = CACurrentMediaTime()
                XCTAssertEqual(image.width, 1800)
                print("Money \(name) page=\(index) capture=\((captured-turn)*1000) metal=\((drawn-captured)*1000) image=\((shown-drawn)*1000)")
            }
        }
    }

    func testWhereMoneyIndexLeadingPadding() throws {
        try checkWhereMoneyIndexLeadingPadding()
    }

    private func checkWhereMoneyIndexLeadingPadding() throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_WHERE_MONEY_IS_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_WHERE_MONEY_IS_FIXTURE to the unpacked EPUB directory")
        }
        let book = FileLayoutBook(source: .directory(URL(fileURLWithPath: path)),
                                  paths: ["e9781982185169/xhtml/index.xhtml"])
        let chapter = try book.chapter(at: 0)
        let entry = try XCTUnwrap(chapter.elements.first { $0.attributes["id"] == "idx1_1" })
        let css = EBookCSS(chapter: chapter, publication: book, viewport: .init(width: 480, height: 740))
        let authoredStyle = css.declarations(for: entry)
        XCTAssertEqual(authoredStyle["padding-left"], "0.8em")
        XCTAssertEqual(authoredStyle["text-indent"], "-0.8em")
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 480, height: 740), appearance: .init()), imageDimensions: [:])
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
            let config = EBookLayout.Configuration(viewport: .init(width: 800, height: 420),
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
            let hit = try XCTUnwrap(layout.hit(at: .init(x: rect.midX, y: rect.midY), onPage: 0))
            XCTAssertTrue((0...1).contains(hit.logicalOffset))
        }
    }

    func testDoubleColumnPaginationReusesCompletedHostWithoutReadingItAgain() throws {
        var book = try LayoutBook(["<p>Prefix</p>", "<p>Host</p>", "<p>Continuation</p>"])
        let config = EBookLayout.Configuration(viewport: .init(width: 960, height: 640),
                                               appearance: .init(columns: .double), leftPageSection: 1)
        let host = try EBookLayout.paginatedSection(package: book, chapter: book.chapters[1],
                                                     configuration: config, imageDimensions: [:])
        let frame = try XCTUnwrap(host.followingContinuation?.frame)
        book.onChapterRead = { _ in XCTFail("Opening lookup repeated pagination") }
        let opening = book.chapterOpenings.opening(for: book.chapters[2], in: book, configuration: config)
        XCTAssertEqual(opening?.host, 1)
        XCTAssertEqual(opening?.frame, frame)
    }

    func testDoubleColumnContinuationRespectsReopeningBoundary() throws {
        let book = try LayoutBook(["<p>First chapter.</p>", "<p>Second chapter.</p>"])
        var config = EBookLayout.Configuration(viewport: .init(width: 960, height: 640),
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
                                     configuration: .init(viewport: .init(width: 480, height: 360),
                                                          appearance: .init(columns: .single)))
        let fragments = layout.pages.compactMap { $0.table?.fragment }
        XCTAssertGreaterThan(fragments.count, 1)
        var offsets = Set<Int>()
        for fragment in fragments {
            for cell in fragment.cells where !cell.repeatHeading {
                let line = try XCTUnwrap(cell.lines.first)
                let point = CGPoint(x: line.bounds.midX, y: line.bounds.midY)
                let hit = try XCTUnwrap(layout.tableHit(at: point.bookPoint, in: fragment))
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
                                     configuration: .init(viewport: size.bookSize, appearance: .init()))
        XCTAssertEqual(layout.pages.count, 1)
        let point = try XCTUnwrap(layout.fixedTextPoint(for: 0, onPage: 0))
        XCTAssertTrue((0...1).contains(point.x) && (0...1).contains(point.y))
        let corner = LayoutPagePoint(x: 1, y: 1)
        XCTAssertEqual(corner.panOffset(in: .init(origin: .zero, size: size.bookSize), canvas: size.bookSize,
                                        viewport: .init(width: 300, height: 400), at: .zero),
                       .init(x: 180, y: 240))
    }
}

extension LayoutTests {
    @MainActor
    func testDefaultLinkDistinguishesVisitedWithoutUnderline() throws {
        let book = try LayoutBook(["""
            <p><a id="dest" href="next.xhtml">Next chapter</a></p>
            """])
        let chapter = try book.chapter(at: 0)
        let anchor = try XCTUnwrap(chapter.element(withFragment: "dest"))
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 600, height: 500), appearance: .init(columns: .single)))
        var page = EBookNativePage(layout: layout, index: 0)
        func linkRed() throws -> Double {
            let frame = try XCTUnwrap(EBookTextPageSnapshot(page))
            let commands = try XCTUnwrap(frame.surface.artwork.hbAtlas).commands
            XCTAssertFalse(commands.contains {
                if case .fillPath(_, let path) = $0 { return path.count == 5 }
                return false
            })
            return try XCTUnwrap(commands.compactMap {
                if case .text(_, let color) = $0 { return color.components.x }
                return nil
            }.first)
        }
        let unvisited = try linkRed()
        page.linkState.hoveredPath = anchor.path
        XCTAssertEqual(try linkRed(), unvisited)
        page.linkState.visited.insert(try XCTUnwrap(anchor.link))
        let visited = try linkRed()
        XCTAssertGreaterThan(visited, unvisited)
        page.linkState.hoveredPath = nil
        XCTAssertEqual(try linkRed(), visited)
    }

    func testDisplayUnitPreflightAndPlacement() throws {
        let book = try LayoutBook(["<p>Native page</p>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                                     configuration: .init(viewport: .init(width: 400, height: 600),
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

    func render(_ scene: SVGScene, in canvas: any BookCanvas) throws {
        guard let context = (canvas as? SystemCanvas)?.raw else { throw SVGError.unsupported("canvas") }
        try SVGMetalCanvas.draw(scene, in: context)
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
                                         configuration: .init(viewport: size.bookSize, appearance: .init()))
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
                XCTAssertTrue(images.draw(.init(path: "art.svg"), in: .init(x: 10, y: 20, width: Double(width), height: 100),
                                          context: SystemCanvas(context), svgImageElement: false))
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
                                     configuration: .init(viewport: size.bookSize, appearance: .init()))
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
                XCTAssertTrue(images.draw(.init(path: "same.svg"), in: .init(x: 0, y: 0, width: 200, height: 100),
                                          context: SystemCanvas(context), svgImageElement: false))
                XCTAssertEqual(bytes[20 * 960 + 20 * 4 + (color == "red" ? 0 : 2)], 255)
                XCTAssertTrue(images.draw(.init(path: "same.svg", fragment: "right"),
                                          in: .init(x: 0, y: 0, width: 100, height: 100),
                                          context: SystemCanvas(context), svgImageElement: false))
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

extension LayoutTests {
    private func contours(for page: PDFPage) throws -> EBookPDFTextContours? {
        let document = try XCTUnwrap(page.document)
        let source = try PDFDocumentRef(data: XCTUnwrap(document.dataRepresentation()))
        let native = try XCTUnwrap(source.page(at: document.index(for: page) + 1))
        return try EBookPDFTextContours(glyphs: native.stretchedTextContours())
    }

    private func renderedPDF(_ layout: EBookLayout, size: CGSize, copies: Int = 1) throws -> PDFDocument {
        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: size)
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        let pdf = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        for _ in 0..<copies {
            pdf.beginPDFPage(nil)
            pdf.translateBy(x: 0, y: size.height)
            pdf.scaleBy(x: 1, y: -1)
            SystemPageRenderer().draw(EBookNativePage(layout: layout, index: 0), in: pdf)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        return try XCTUnwrap(PDFDocument(data: data as Data))
    }

    /// A searchable layer must not replace or obscure the visible HB artwork.
    private func checkPDFInk(_ page: PDFPage, size: CGSize, in selected: CGRect) throws {
        let pixels = try rgba(Int(size.width), Int(size.height)) { context in
            page.draw(with: .mediaBox, to: context)
        }
        let region = selected.integral.intersection(CGRect(origin: .zero, size: size))
        XCTAssertFalse(region.isEmpty)
        guard !region.isEmpty else { return }
        var ink = 0
        for y in Int(region.minY)..<Int(region.maxY) {
            for x in Int(region.minX)..<Int(region.maxX) {
                let offset = (y * Int(size.width) + x) * 4
                if pixels[offset] < 128 && pixels[offset + 3] > 128 { ink += 1 }
            }
        }
        XCTAssertGreaterThan(ink, 20)
    }

    func testHBStretchedSVGSearchablePDF() throws {
        let size = CGSize(width: 400, height: 260)
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="400" height="260">
          <defs><path id="arc" d="M15 140 Q195 -20 375 140"/></defs>
          <g font-family="Helvetica" font-size="26">
            <text text-anchor="middle"><textPath href="#arc" method="stretch" startOffset="50%">River 中文</textPath></text>
            <text transform="translate(25 12) scale(1.1)" textLength="112" lengthAdjust="spacingAndGlyphs">
              <textPath path="M10 152 Q150 230 300 152" method="stretch" startOffset="20%">Wave</textPath>
            </text>
            <text><textPath path="M270 20 Q395 40 335 242" method="stretch" startOffset="12%">Bend</textPath></text>
          </g>
        </svg>
        """
        let book = try LayoutBook([svg], fixed: size, standalone: true)
        let chapter = try book.chapter(at: 0)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: size.bookSize, appearance: .init()))
        let lines = layout.pages[0].columns.flatMap(\.lines)
        XCTAssertFalse(lines.isEmpty)
        XCTAssertTrue(lines.allSatisfy { $0.textBackend == .harfBuzz })
        let spread = try renderedPDF(layout, size: size, copies: 3)
        let selection = PDFSelection(document: spread)
        for index in 0..<3 {
            let page = try XCTUnwrap(spread.page(at: index))
            let range = [NSRange(location: 9, length: 9), NSRange(location: 0, length: 18),
                         NSRange(location: 0, length: 5)][index]
            selection.add(try XCTUnwrap(page.selection(for: range)))
        }
        XCTAssertEqual(selection.pages.count, 3)
        for (index, page) in selection.pages.enumerated() {
            let contours = try XCTUnwrap(self.contours(for: page))
            let lines = selection.selectionsByLine().filter { $0.pages.first === page }.map { $0.bounds(for: page) }
            XCTAssertEqual(lines.count, [2, 3, 1][index])
            let extra = CGRect(x: 10, y: 5, width: 30, height: 12)
            let highlight = EBookPDFTextContours.highlight(lines: lines + [extra], contours: contours)
            XCTAssertEqual(highlight.boxes, [extra])
            let ink = try XCTUnwrap(highlight.ink)
            let expected = CGMutablePath()
            for word in [["Wave", "Bend"], ["River 中文", "Wave", "Bend"], ["River"]][index] {
                let match = try XCTUnwrap(spread.findString(word, withOptions: []).first { $0.pages.first === page })
                expected.addPath(try XCTUnwrap(contours.highlight(in: match.bounds(for: page))))
            }
            XCTAssertEqual(ink, expected)
        }

        let document = try renderedPDF(layout, size: size)
        let page = try XCTUnwrap(document.page(at: 0))
        let width = Int(size.width), height = Int(size.height)
        let rendered = try rgba(width, height) { page.draw(with: .mediaBox, to: $0) }
        let contours = try XCTUnwrap(self.contours(for: page))
        // Dragging either end of a curved word must retain every individual
        // glyph, including the narrow advances at the steep end of the bend.
        let bend = try XCTUnwrap(document.findString("Bend", withOptions: []).first)
        let parts = CGMutablePath()
        let range = bend.range(at: 0, on: page)
        for offset in range.location..<NSMaxRange(range) {
            let letter = try XCTUnwrap(page.selection(for: NSRange(location: offset, length: 1)))
            parts.addPath(try XCTUnwrap(contours.highlight(in: letter.bounds(for: page)), "offset \(offset)"))
        }
        XCTAssertEqual(parts, contours.highlight(in: bend.bounds(for: page)))
        let text = try XCTUnwrap(page.string)
        XCTAssertEqual(text.split(whereSeparator: \.isWhitespace), ["River", "中文", "Wave", "Bend"])
        // Bend crosses the point at which the path becomes predominantly vertical.
        // PDFKit must keep the word searchable even across that transition.
        for token in ["River 中文", "River", "中文", "Wave", "Bend", "R", "文", "W"] {
            let matches = document.findString(token, withOptions: [])
            XCTAssertEqual(matches.count, 1, token)
            let hit = try XCTUnwrap(matches.first).bounds(for: page)
            let range = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: token)))
            let cell = layout.selectionRects(for: range, onPage: 0).reduce(CGRect.null) { $0.union($1.platformRect) }
            XCTAssertFalse(cell.isEmpty)
            let ink = try XCTUnwrap(contours.highlight(in: hit), token)
            XCTAssertTrue(ink.boundingBoxOfPath.intersects(hit), token)
            let mask = try rgba(width, height) { ctx in
                ctx.addPath(ink)
                ctx.fillPath()
            }
            var covered = 0, outside = 0
            for i in stride(from: 0, to: mask.count, by: 4) where mask[i + 3] > 128 {
                covered += 1
                if rendered[i] > 160 || rendered[i + 3] < 100 { outside += 1 }
            }
            XCTAssertGreaterThan(covered, 20, token)
            XCTAssertLessThan(outside, max(2, covered / 20), token)
            // An individual hit cannot pick up the neighboring letter or fill its whitespace.
            if token.count == 1 {
                let pdfCell = CGRect(x: cell.minX, y: size.height - cell.maxY, width: cell.width, height: cell.height)
                XCTAssertTrue(pdfCell.insetBy(dx: -2, dy: -2).contains(ink.boundingBoxOfPath), token)
                XCTAssertLessThan(CGFloat(covered), hit.width * hit.height * 0.75, token)
            }
            // PDFKit uses the line height even for a one-letter selection.
            XCTAssertTrue(hit.contains(CGPoint(x: cell.midX, y: size.height - cell.midY)), token)
            if token.count > 1 {
                XCTAssertEqual(hit.midX, cell.midX, accuracy: 4, token)
                XCTAssertEqual(size.height - hit.midY, cell.midY, accuracy: 5, token)
                try checkPDFInk(page, size: size, in: cell)
            }
        }
    }

    func testHBSystemTypography() throws {
        let book = try LayoutBook([#"<p style="font-family:Helvetica">Hello <b>中文</b> <span lang="ar">العربية</span></p>"#])
        let chapter = try book.chapter(at: 0)
        let css = EBookCSS(chapter: chapter, publication: book, viewport: .init(width: 500, height: 300))
        let typography = try EBookTypography(chapter: chapter, stylesheet: css,
                                             appearance: .init(), publication: book)
        let text = typography.attributed
        XCTAssertGreaterThan(text.length, 0)
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, _, _ in
            let font = attributes[.ebookHBFont] as? EBookHBFont
            XCTAssertNotNil(font?.metrics)
            XCTAssertTrue(attributes[.ebookHBParagraph] is EBookHBParagraph)
            XCTAssertNil(attributes[.font])
            XCTAssertNil(attributes[.paragraphStyle])
        }
    }

    @MainActor
    func testHBDefaultAtlasFractionalBaselines() async throws {
        let prose = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 60)
        let book = try LayoutBook(["<p style='line-height:1.35'>\(prose)</p>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 640, height: 800),
                                 appearance: .init(columns: .single)))
        let snapshot = try XCTUnwrap(EBookTextPageSnapshot(EBookNativePage(layout: layout, index: 0)))
        let metal = try EBookMetalPageRenderer.makeDefault()
        let trace = MVGFrameTrace()
        let frame = try await MVGFrameTrace.$current.withValue(trace) { try await metal.frame(snapshot) }
        let texture = try XCTUnwrap(frame.texture)
        XCTAssertEqual(texture.width, frame.width)
        XCTAssertEqual(texture.height, frame.height)
        XCTAssertEqual(texture.pixelFormat, .bgra8Unorm)
        XCTAssertEqual(metal.statistics.readbacks, 0)
        let image = try frame.systemImage()
        XCTAssertGreaterThan(trace.directGlyphBatches, 0)
        assertFixedPixels(try rgba(SystemPageRenderer().render(snapshot)), try rgba(image),
                          label: "HB fractional baselines")
    }

    @MainActor
    func testHBMetalFailureKeepsLayoutAndSystemPixels() async throws {
        let book = try LayoutBook(["<p>HarfBuzz 中文 العربية</p>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 480, height: 320),
                                 appearance: .init(columns: .single)))
        let page = EBookNativePage(layout: layout, index: 0)
        let snapshot = try XCTUnwrap(EBookTextPageSnapshot(page))
        let system = SystemPageRenderer()
        let expected = try rgba(system.render(snapshot))
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let budget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 1024, inFlight: 1)
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: device, budget: budget))
        let window = EBookMetalSurface(renderer: metal)
        do {
            _ = try await window.display(.page(snapshot))
            XCTFail("Expected Metal budget exhaustion")
        } catch {
            guard case .fallback(.budget) = window.path else { return XCTFail("Unexpected error: \(error)") }
        }
        let renderer = EBookTextPageRenderer(system: { try system.render($0) },
                                             mvg: { _ in throw EBookFallbackReason.unsupported })
        let recovered = try await renderer.render(snapshot)
        guard case .fallback(.unsupported) = recovered.path else { return XCTFail("Expected system drawing") }
        XCTAssertTrue(try rgba(recovered.output) == expected)
        XCTAssertEqual(layout.textBackend, .harfBuzz)
        XCTAssertTrue(layout.pages[0].columns.flatMap(\.lines).allSatisfy { $0.textBackend == .harfBuzz })
    }

    func testHBArabicPDFSearch() throws {
        let word = "العربية"
        let book = try LayoutBook(["<p>Latin \(word)</p>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 500, height: 300),
                                 appearance: .init(columns: .single)))
        let data = try SystemPageRenderer().pdfData(for: layout)
        let document = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(document.page(at: 0))
        XCTAssertTrue(try XCTUnwrap(page.string).contains(word))
        let matches = document.findString(word, withOptions: [])
        XCTAssertEqual(matches.count, 1)
        let bounds = try XCTUnwrap(matches.first).bounds(for: page)
        let selection = layout.selectionRects(for: 6..<13, onPage: 0).reduce(CGRect.null) { $0.union($1.platformRect) }
        XCTAssertEqual(bounds.minX, selection.minX, accuracy: 2)
        XCTAssertEqual(bounds.maxX, selection.maxX, accuracy: 2)
    }

    func testHBArabicLigatureAndMarkSelections() throws {
        let size = CGSize(width: 500, height: 300)
        for word in ["لا", "سلام", "لَا", "السَّلَامُ", "عَلَيْكُمْ", "السَّلَامُ عَلَيْكُمْ"] {
            let book = try LayoutBook(["<p>Latin \(word) end</p>"])
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                configuration: .init(viewport: size.bookSize, appearance: .init(columns: .single)))
            let data = try SystemPageRenderer().pdfData(for: layout)
            let document = try XCTUnwrap(PDFDocument(data: data))
            let page = try XCTUnwrap(document.page(at: 0))
            let text = try XCTUnwrap(page.string)
            let range = (text as NSString).range(of: word, options: .literal)
            XCTAssertNotEqual(range.location, NSNotFound, text)
            guard range.location != NSNotFound else { continue }
            let selected = try XCTUnwrap(page.selection(for: range))
            let matches = document.findString(word, withOptions: [])
            XCTAssertEqual(matches.count, 1, word)
            let expected = layout.selectionRects(for: 6..<(6 + word.utf16.count), onPage: 0)
                .reduce(CGRect.null) { $0.union($1.platformRect) }
            try checkPDFInk(page, size: size, in: expected)
            for selection in [selected, try XCTUnwrap(matches.first)] {
                XCTAssertEqual(selection.string, word)
                let rect = selection.bounds(for: page)
                XCTAssertEqual(rect.minX, expected.minX, accuracy: 2, word)
                XCTAssertEqual(rect.maxX, expected.maxX, accuracy: 2, word)
                XCTAssertEqual(size.height - rect.midY, expected.midY, accuracy: 4, word)
            }
        }
    }

    func testHBSearchablePDF() throws {
        let book = try LayoutBook([#"<p>Quartz <b>River</b> 2026 中文 <span style="font-family:Times">office</span></p>"#])
        let size = CGSize(width: 500, height: 300)
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: size.bookSize, appearance: .init(columns: .single)))
        let lines = layout.pages[0].columns.flatMap(\.lines)
        XCTAssertFalse(lines.isEmpty)
        XCTAssertTrue(lines.allSatisfy { $0.textBackend == .harfBuzz })
        let document = try renderedPDF(layout, size: size)
        let page = try XCTUnwrap(document.page(at: 0))
        XCTAssertNil(try contours(for: page))
        XCTAssertEqual(page.string?.trimmingCharacters(in: .whitespacesAndNewlines), "Quartz River 2026 中文 office")
        let matches = document.findString("River", withOptions: [])
        XCTAssertEqual(matches.count, 1)
        let bounds = try XCTUnwrap(matches.first).bounds(for: page)
        let selected = try XCTUnwrap(layout.selectionRects(for: 7..<12, onPage: 0).first)
        XCTAssertEqual(bounds.midX, selected.midX, accuracy: 2)
        XCTAssertEqual(size.height - bounds.midY, selected.midY, accuracy: 4)
        try checkPDFInk(page, size: size, in: selected.platformRect)
    }

    @MainActor
    func testHBLegacyLayoutPreferences() async throws {
        let legacy = try JSONEncoder().encode(LayoutAppearance())
        var appearance = try JSONDecoder().decode(LayoutAppearance.self, from: legacy)
        appearance.columns = .double
        let book = try LayoutBook([String(repeating: "<p>Hello <strong>world</strong> Cafe\u{301} 你好 بالعربية.</p>", count: 24)])
        let chapter = try book.chapter(at: 0)
        let config = EBookLayout.Configuration(viewport: .init(width: 640, height: 270), appearance: appearance)
        for old in ["coreText", "harfBuzz"] {
            var values = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
            values["textLayoutBackend"] = old
            values["epubDrawingBackend"] = "coreGraphics"
            let migrated = try JSONDecoder().decode(LayoutAppearance.self, from: JSONSerialization.data(withJSONObject: values))
            XCTAssertEqual(migrated.epubDrawingBackend, .coreGraphics)
            let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(migrated)) as? [String: Any]
            XCTAssertNil(saved?["textLayoutBackend"])
        }
        XCTAssertEqual(try JSONDecoder().decode(LayoutAppearance.self, from: JSONEncoder().encode(config.appearance)),
                       config.appearance)
        let layout = try EBookLayout(package: book, chapter: chapter, configuration: config)
        XCTAssertEqual(layout.textBackend, .harfBuzz)
        XCTAssertGreaterThan(layout.pages.count, 1)
        XCTAssertEqual(layout.pages[0].columns.count, 2)
        var offset = 0
        for index in layout.pages.indices {
            let range = try XCTUnwrap(layout.logicalRange(onPage: index))
            XCTAssertEqual(range.lowerBound, offset)
            offset = range.upperBound
            XCTAssertTrue(layout.pages[index].columns.flatMap(\.lines).allSatisfy { $0.textBackend == .harfBuzz })
        }
        XCTAssertEqual(offset, chapter.text.string.utf16.count)
        let range = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "Hello")))
        let rect = try XCTUnwrap(layout.selectionRects(for: range, onPage: 0).first)
        let hit = try XCTUnwrap(layout.hit(at: .init(x: rect.minX + 0.1, y: rect.midY), onPage: 0))
        XCTAssertEqual(hit.logicalOffset, range.lowerBound)
        let native = EBookNativePage(layout: layout, index: 0, selection: nil, highlights: [])
        let snapshot = try XCTUnwrap(EBookTextPageSnapshot(native))
        let system = SystemPageRenderer()
        let pixels = try rgba(system.render(snapshot))
        XCTAssertTrue(stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] < 128 && pixels[$0+3] > 0 })
        let direct = try rgba(640, 270) { canvas in
            canvas.translateBy(x: 0, y: 270)
            canvas.scaleBy(x: 1, y: -1)
            system.draw(native, in: canvas)
        }
        assertFixedPixels(direct, pixels, label: "HarfBuzz direct and snapshot")
        let metal = EBookMetalPageRenderer(renderer: try MVGRenderer(device: XCTUnwrap(MTLCreateSystemDefaultDevice())))
        assertFixedPixels(try await rgba(metal.render(snapshot)), pixels, label: "HarfBuzz MVG and system")
    }

    func testHBVerticalRuby() throws {
        let book = try LayoutBook(["""
        <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="ja"><body style="writing-mode: vertical-rl">
        <p>朝の<ruby>東京<rt>とうきょう</rt></ruby>を歩く。</p></body></html>
        """], standalone: true)
        let chapter = try book.chapter(at: 0)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 280, height: 320),
                                 appearance: .init(columns: .single)))
        XCTAssertEqual(layout.textBackend, .harfBuzz)
        let reading = try XCTUnwrap(chapter.rubyReadings.first)
        let match = EBookChapter.RubySearchMatch(path: reading.path, base: reading.base, range: 0..<reading.text.length)
        let frame = try XCTUnwrap(layout.rubySearchRects(for: match, onPage: 0).first)
        let hit = try XCTUnwrap(layout.hit(at: .init(x: frame.midX, y: frame.midY), onPage: 0))
        XCTAssertTrue(hit.isRuby)
        XCTAssertEqual(hit.logicalOffset, reading.base.lowerBound)
        XCTAssertNotNil(try EBookTextPageSnapshot(.init(layout: layout, index: 0, selection: reading.base)))
    }

    func testHBVerticalAndTablePagination() throws {
        let config = EBookLayout.Configuration(viewport: .init(width: 360, height: 300),
                                                appearance: .init(columns: .single))
        for direction in ["vertical-rl", "vertical-lr"] {
            let prose = String(repeating: "<p>清晨的渡口，薄雾沿着河岸慢慢散去。</p>", count: 10)
            let book = try LayoutBook(["""
            <html xmlns="http://www.w3.org/1999/xhtml"><body style="writing-mode: \(direction)">\(prose)</body></html>
            """], standalone: true)
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0), configuration: config)
            XCTAssertEqual(layout.textBackend, .harfBuzz)
            XCTAssertGreaterThan(layout.pages.count, 1)
            let lines = layout.pages[0].columns.flatMap(\.lines)
            let first = try XCTUnwrap(lines.first)
            let second = try XCTUnwrap(lines.dropFirst().first)
            XCTAssertEqual(first.baseline.x > second.baseline.x, direction == "vertical-rl")
            let point = CGPoint(x: first.bounds.midX, y: first.bounds.midY)
            let hit = try XCTUnwrap(layout.hit(at: point.bookPoint, onPage: 0))
            XCTAssertFalse(layout.selectionRects(for: hit.logicalOffset..<(hit.logicalOffset + 1), onPage: 0).isEmpty)
        }
        let rows = String(repeating: "<tr><td>Cell</td><td>Value</td></tr>", count: 32)
        let table = try LayoutBook(["<table><tbody>\(rows)</tbody></table>"])
        let layout = try EBookLayout(package: table, chapter: table.chapter(at: 0), configuration: config)
        XCTAssertEqual(layout.textBackend, .harfBuzz)
        let fragments = layout.pages.compactMap { $0.table?.fragment }
        XCTAssertFalse(fragments.isEmpty)
        for fragment in fragments {
            let lines = fragment.cells.flatMap(\.lines)
            XCTAssertFalse(lines.isEmpty)
            XCTAssertTrue(lines.allSatisfy { $0.textBackend == .harfBuzz })
            let first = try XCTUnwrap(lines.first)
            let hit = try XCTUnwrap(layout.tableHit(at: .init(x: first.bounds.midX, y: first.bounds.midY), in: fragment))
            XCTAssertTrue(fragment.source.contains(hit.logicalOffset))
        }
        XCTAssertGreaterThan(layout.pages.compactMap { $0.table?.fragment }.count, 1)
    }
}

extension LayoutTests {
    func testHBMixedAndVerticalTables() throws {
        for direction in ["vertical-rl", "vertical-lr"] {
            let mixed = try mixedLayout(direction, flow: .paginated)
            let lines = mixed.pages.flatMap(\.columns).flatMap(\.lines)
            XCTAssertTrue(lines.allSatisfy { $0.textBackend == .harfBuzz })
            XCTAssertTrue(lines.contains { $0.mode == .horizontal })
            XCTAssertTrue(lines.contains { $0.mode == mixed.writingMode })
            XCTAssertEqual(mixed.pages.indices.map { mixed.visibleText(onPage: $0) }.joined(), mixed.chapter.text.string)
            let word = try XCTUnwrap(mixed.chapter.element(withFragment: "word")?.range)
            let rect = try XCTUnwrap(mixed.selectionRects(for: word, onPage: 0).first)
            let hit = try XCTUnwrap(mixed.hit(at: .init(x: rect.midX, y: rect.midY), onPage: 0))
            XCTAssertTrue(word.contains(hit.logicalOffset))
            let table = try ordinaryTableLayout(direction)
            let cells = table.pages.compactMap(\.table).flatMap(\.fragment.cells)
            XCTAssertTrue(cells.contains { $0.repeatHeading })
            XCTAssertTrue(cells.flatMap(\.lines).allSatisfy { $0.textBackend == .harfBuzz && $0.mode == table.writingMode })
            XCTAssertTrue(table.pages.flatMap(\.columns).flatMap(\.lines).allSatisfy { $0.textBackend == .harfBuzz })
        }
    }

    @MainActor
    func testHBFixedLayout() async throws {
        let size = CGSize(width: 480, height: 640)
        let book = try LayoutBook(["""
        <p style="position:absolute;left:80px;top:100px">Fixed <strong>text</strong></p>
        <div style="position:absolute;left:40px;top:220px">Before <span style="display:inline-block;width:90px">box</span> after</div>
        """], fixed: size)
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: size.bookSize, appearance: .init()))
        let lines = layout.pages[0].columns.flatMap(\.lines)
        XCTAssertGreaterThan(lines.count, 1)
        XCTAssertTrue(lines.allSatisfy { $0.textBackend == .harfBuzz })
        XCTAssertNotNil(layout.fixedTextPoint(for: 0, onPage: 0))
        let rect = try XCTUnwrap(layout.selectionRects(for: 0..<5, onPage: 0).first)
        XCTAssertNotNil(layout.hit(at: .init(x: rect.midX, y: rect.midY), onPage: 0))
        let page = EBookNativePage(layout: layout, index: 0, selection: nil)
        let pixels = try rgba(480, 640) { context in
            context.translateBy(x: 0, y: 640)
            context.scaleBy(x: 1, y: -1)
            SystemPageRenderer().draw(page, in: context)
        }
        XCTAssertTrue(stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] < 128 && pixels[$0+3] > 0 })
    }

    func testHBFloatsAndSpanningFigures() throws {
        let art = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="140" height="85"><rect width="140" height="85"/></svg>"#.utf8)
        let prose = String(repeating: "A river flows through the city. ", count: 24)
        for side in ["left", "right"] {
            let book = try LayoutBook(["<p><img src='art.svg' style='float:\(side);width:100px'/>\(prose)</p>"],
                                      images: ["art.svg": art])
            let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
                configuration: .init(viewport: .init(width: 420, height: 390),
                                     appearance: .init(columns: .single)))
            let image = try XCTUnwrap(layout.pages.first?.floatingImages.first)
            let lines = layout.pages[0].columns.flatMap(\.lines)
            XCTAssertTrue(lines.allSatisfy { $0.textBackend == .harfBuzz })
            XCTAssertTrue(lines.contains { $0.bounds.minY < image.rect.maxY })
            XCTAssertTrue(lines.contains { $0.bounds.minY > image.rect.maxY })
            XCTAssertFalse(lines.contains { $0.bounds.intersects(image.rect.insetBy(dx: 1, dy: 1)) })
        }
        let book = try LayoutBook(["<p>Before</p><figure style='column-span:all'><img src='art.svg'/><figcaption>Caption</figcaption></figure><p>\(prose)</p>"],
                                  images: ["art.svg": art])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 680, height: 410),
                                 appearance: .init(columns: .double)))
        XCTAssertEqual(layout.pages.flatMap(\.spanningImages).count, 1)
        XCTAssertTrue(layout.pages.flatMap(\.columns).flatMap(\.lines).allSatisfy { $0.textBackend == .harfBuzz })
    }
}

extension LayoutTests {
    @MainActor
    func testHBSVGPathRotationAndLength() async throws {
        let size = CGSize(width: 320, height: 300)
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="320" height="300">
          <defs><path id="slope" d="M10 105 L290 35"/></defs>
          <g font-family="Helvetica" font-size="24">
            <text><textPath href="#slope" startOffset="30%">ABC</textPath></text>
            <text><textPath path="M20 160 Q160 80 300 160" method="stretch" startOffset="42%">DEF</textPath></text>
            <text x="35 125 210" y="200" rotate="0 90">III</text>
            <text x="25" y="270" textLength="240" lengthAdjust="spacingAndGlyphs">Wide</text>
          </g>
        </svg>
        """
        let book = try LayoutBook([svg], fixed: size, standalone: true)
        let chapter = try book.chapter(at: 0)
        let source = chapter.text.string as NSString
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: size.bookSize, appearance: .init()))
        XCTAssertTrue(layout.pages[0].columns.flatMap(\.lines).allSatisfy { $0.textBackend == .harfBuzz })
        let pixels = try rgba(320, 300) { context in
            context.translateBy(x: 0, y: 300)
            context.scaleBy(x: 1, y: -1)
            SystemPageRenderer().draw(EBookNativePage(layout: layout, index: 0), in: context)
        }
        var cells: [CGRect] = []
        for word in ["ABC", "DEF", "III", "Wide"] {
            let range = try XCTUnwrap(Range(source.range(of: word)))
            for i in range {
                let rect = try XCTUnwrap(layout.selectionRects(for: i..<(i + 1), onPage: 0).first, "HB \(word)")
                cells.append(rect.platformRect)
                let center = CGPoint(x: rect.midX, y: rect.midY)
                let hit = try XCTUnwrap(layout.hit(at: center.bookPoint, onPage: 0))
                XCTAssertTrue((i...i + 1).contains(hit.logicalOffset), "HB \(word) \(i)")
                let box = rect.integral.intersection(.init(origin: .zero, size: size.bookSize))
                XCTAssertFalse(box.isEmpty)
                guard !box.isEmpty else { continue }
                var ink = false
                for y in Int(box.minY)..<Int(box.maxY) {
                    for x in Int(box.minX)..<Int(box.maxX) {
                        let offset = (299 - y) * 320 + x
                        if pixels[offset * 4 + 3] > 64 { ink = true }
                    }
                }
                XCTAssertTrue(ink, "HB \(word) \(rect)")
            }
        }
        XCTAssertGreaterThan(cells[0].midX, 90)
        XCTAssertLessThan(cells[2].midY, cells[0].midY)
        XCTAssertGreaterThan(cells[3].midX, 120)
        XCTAssertGreaterThan(cells[6].height, cells[6].width)
        XCTAssertGreaterThan(cells[7].width, cells[7].height)
        XCTAssertGreaterThan(cells[8].width, cells[8].height)
        XCTAssertEqual(cells[9].union(cells[12]).width, 240, accuracy: 1)
    }

    @MainActor
    func testHBSVGGradientVerticalAndPositionedLigature() async throws {
        let size = CGSize(width: 260, height: 220)
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="260" height="220">
          <defs><linearGradient id="ink"><stop stop-color="red"/>
            <stop offset="1" stop-color="blue"/></linearGradient></defs>
          <text x="20 100 150" y="55" font-family="Times" font-size="36" fill="url(#ink)">fix</text>
          <text x="215" y="20" writing-mode="vertical-rl" font-size="24">中A文</text>
          <text x="15" y="105" font-size="20" style="inline-size:85px">first next last</text>
        </svg>
        """
        let book = try LayoutBook([svg], fixed: size, standalone: true)
        let chapter = try book.chapter(at: 0)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: size.bookSize, appearance: .init()))
        XCTAssertTrue(layout.pages[0].columns.flatMap(\.lines).allSatisfy { $0.textBackend == .harfBuzz })
        func bounds(_ token: String) throws -> CGRect {
            let range = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: token)))
            let box = layout.selectionRects(for: range, onPage: 0).reduce(CGRect.null) { $0.union($1.platformRect) }
            XCTAssertFalse(box.isEmpty, token)
            return box
        }
        XCTAssertEqual(try bounds("i").minX, 100, accuracy: 1)
        XCTAssertEqual(try bounds("x").minX, 150, accuracy: 1)
        let top = try bounds("中"), middle = try bounds("A"), bottom = try bounds("文")
        XCTAssertLessThan(top.midY, middle.midY)
        XCTAssertLessThan(middle.midY, bottom.midY)
        XCTAssertEqual(top.midX, bottom.midX, accuracy: 1)
        XCTAssertGreaterThan(try bounds("last").midY, try bounds("first").midY + 10)
        let pixels = try rgba(260, 220) { context in
            context.translateBy(x: 0, y: 220)
            context.scaleBy(x: 1, y: -1)
            SystemPageRenderer().draw(EBookNativePage(layout: layout, index: 0), in: context)
        }
        let offsets = stride(from: 0, to: pixels.count, by: 4)
        XCTAssertTrue(offsets.contains { pixels[$0] > 128 && pixels[$0 + 2] < 80 })
        XCTAssertTrue(offsets.contains { pixels[$0 + 2] > 128 && pixels[$0] < 80 })
    }

    @MainActor
    func testHBFixedSVGText() async throws {
        let size = CGSize(width: 240, height: 240)
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="240" height="240">
        <text x="120" y="80" font-size="24" text-anchor="middle">Book</text>
        <text x="12" y="165">River <tspan x="110" y="180">bank</tspan></text></svg>
        """
        let book = try LayoutBook([svg], fixed: size, standalone: true)
        let chapter = try book.chapter(at: 0)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: size.bookSize, appearance: .init()))
        let lines = layout.pages[0].columns.flatMap(\.lines)
        XCTAssertGreaterThanOrEqual(lines.count, 3)
        XCTAssertTrue(lines.allSatisfy { $0.textBackend == .harfBuzz })
        let range = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "Book")))
        let rect = layout.selectionRects(for: range, onPage: 0).reduce(CGRect.null) { $0.union($1.platformRect) }
        XCTAssertFalse(rect.isEmpty)
        XCTAssertEqual(rect.midX, 120, accuracy: 2)
        let hit = try XCTUnwrap(layout.hit(at: .init(x: rect.midX, y: rect.midY), onPage: 0))
        XCTAssertTrue(range.contains(hit.logicalOffset))
        let pixels = try rgba(240, 240) { context in
            context.translateBy(x: 0, y: 240)
            context.scaleBy(x: 1, y: -1)
            SystemPageRenderer().draw(EBookNativePage(layout: layout, index: 0), in: context)
        }
        XCTAssertTrue(stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] < 128 && pixels[$0 + 3] > 0 })
    }

    func testHBFloatCaptionAndClearance() throws {
        let image = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80"><rect width="120" height="80"/></svg>"#.utf8)
        let book = try LayoutBook(["""
        <figure style="float:left;width:135px"><img src="art.svg"/><figcaption>River</figcaption></figure>
        <p>Near the shore.</p><p style="clear:both">Below the picture.</p>
        """], images: ["art.svg": image])
        let chapter = try book.chapter(at: 0)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 480, height: 420),
                                 appearance: .init(columns: .single)))
        let placed = try XCTUnwrap(layout.pages.first?.floatingImages.first)
        let caption = try XCTUnwrap(layout.pages[0].columns.flatMap(\.lines).first {
            $0.bounds.midY > placed.rect.maxY && placed.exclusion.contains(.init(x: $0.bounds.midX, y: $0.bounds.midY))
        })
        XCTAssertEqual(caption.textBackend, .harfBuzz)
        XCTAssertGreaterThanOrEqual(caption.bounds.minY, placed.rect.maxY)
        let word = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "Below")))
        let rect = try XCTUnwrap(layout.selectionRects(for: word, onPage: 0).first)
        XCTAssertGreaterThanOrEqual(rect.minY, placed.exclusion.maxY - 1)
    }
}

#if os(iOS)
// Exercise the window owner without requiring the OS to exhaust physical memory.
@MainActor
private final class QAWarningReceiver: NSObject {
    let window: EBookMetalSurface
    var barrier: Task<Void, Never>?
    var published: CGImage?
    init(_ renderer: EBookMetalPageRenderer) {
        window = EBookMetalSurface(renderer: renderer)
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(warning), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }
    @objc func warning() {
        published = nil
        barrier = window.releaseResources()
    }
}

extension LayoutTests {
    @MainActor
    func testDeviceWarningCancellationAndReopen() async throws {
        let size = CGSize(width: 420, height: 330)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "horizontal-text", withExtension: "epub", subdirectory: "Fixtures"))
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let system = SystemPageRenderer()
        func reopen() throws -> EBookTextPageSnapshot {
            let book = try FileLayoutBook(source: .archive(Archive(file: url)), paths: ["chapter.xhtml"])
            let chapter = try book.chapter(at: 0)
            let layout = try EBookLayout(package: book, chapter: chapter, configuration: .init(viewport: size.bookSize, appearance: .init()))
            let range = try XCTUnwrap(Range((chapter.text.string as NSString).range(of: "office opens at dawn.")))
            return try XCTUnwrap(EBookTextPageSnapshot(.init(layout: layout, index: 0, selection: range), pixelsPerPoint: 2))
        }
        let sheet = try reopen()
        let reference = try rgba(system.render(sheet))
        let low = try EBookMetalPageRenderer(renderer: MVGRenderer(device: device, budget: MVGBudget(cpuBytes: 8 << 20, gpuBytes: 1024, inFlight: 1)))
        let fallback = try await EBookTextPageRenderer(system: { try system.render($0) }, mvg: low.render).render(sheet)
        guard case .fallback(.budget) = fallback.path else { return XCTFail("Failed to fall back") }
        XCTAssertTrue(try rgba(fallback.output) == reference)
        print("QA GPU budget 1024 fallback exact")
        for cycle in 1...16 {
            let budget = try MVGBudget(cpuBytes: 16 << 20, gpuBytes: 16 << 20, inFlight: 1)
            let engine = try EBookMetalPageRenderer(renderer: MVGRenderer(device: device, budget: budget),
                                                    listBudget: 512 << 10)
            let host = QAWarningReceiver(engine)
            defer { NotificationCenter.default.removeObserver(host) }
            let window = host.window
            host.published = try await window.display(.page(sheet))
            let baseline = engine.statistics.hits
            let obsolete = Task { try await window.display(.page(sheet)) }
            let deadline = ContinuousClock.now + .seconds(3)
            while engine.statistics.hits == baseline && ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertGreaterThan(engine.statistics.hits, baseline)
            NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: UIApplication.shared)
            XCTAssertNil(host.published)
            let drain = try XCTUnwrap(host.barrier)
            let next = try reopen()
            XCTAssertEqual(sheet.selectionCFI, next.selectionCFI)
            let restored = try await window.display(.page(next))
            do { _ = try await obsolete.value; XCTFail("obsolete output") } catch is CancellationError {}
            await drain.value
            let after = await engine.usage()
            XCTAssertEqual(after.inFlight, 0)
            XCTAssertEqual(after.cpuBytes, 0)
            XCTAssertEqual(after.gpuBytes, 0)
            XCTAssertEqual(engine.statistics.bytes, 0)
            guard case .mvg = window.path else { return XCTFail("reopen not Metal") }
            assertFixedPixels(reference, try rgba(restored), label: "warning/reopen \(cycle)")
            await window.releaseResources().value
            print("QA pressure \(cycle) peakGPU=\(after.peakGPUBytes) peakCPU=\(after.peakCPUBytes) drained=\(after.cpuBytes)/\(after.gpuBytes)/\(after.inFlight) deviceAllocated=\(device.currentAllocatedSize)")
        }
    }
}
#endif

import struct GraphicsCore.Point2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Size2D
import enum GraphicsCore.ImageDecoder
import class GraphicsCore.ImageAnimationDecoder

extension CGSize {
    var bookSize: Size2D { .init(width: width, height: height) }
}
extension CGRect {
    var bookRect: Rect2D { .init(origin: origin.bookPoint, size: size.bookSize) }
}
extension Rect2D {
    var platformRect: CGRect { .init(x: origin.x, y: origin.y, width: size.width, height: size.height) }
}
extension CGPoint {
    var bookPoint: Point2D { .init(x: x, y: y) }
}
extension Point2D {
    var platformPoint: CGPoint { .init(x: x, y: y) }
}
extension Size2D {
    var platformSize: CGSize { .init(width: width, height: height) }
}

extension LayoutTests {
    func testPortableRasterDecodingAndWhiteReplacement() throws {
        // Two pixels, opaque white and half-transparent red.
        let data = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4DwIMDA0AHmsFfJfpfoQAAAAASUVORK5CYII="))
        let info = try XCTUnwrap(ImageDecoder.decode(data, mimeType: "image/png", maxSize: nil))
        XCTAssertEqual(info.size, .init(width: 2, height: 1))
        XCTAssertNil(info.pixels)
        XCTAssertNil(ImageDecoder.decode(data, mimeType: "image/jpeg", maxSize: 2))
        XCTAssertNil(ImageDecoder.decode(data, mimeType: "image/png", maxSize: 0))
        XCTAssertNil(ImageDecoder.decode(data.prefix(8), mimeType: "image/png", maxSize: 1))
        let source = try XCTUnwrap(ImageDecoder.decode(data, mimeType: "image/png", maxSize: 2)?.pixels)
        let themed = EBookLayout.withTransparentWhiteBackground(source)
        XCTAssertEqual(Array(themed.bytes), [0, 0, 0, 0, 128, 0, 0, 128])
        XCTAssertEqual(Array(source.bytes), [255, 255, 255, 255, 128, 0, 0, 128])
        let small = try XCTUnwrap(ImageDecoder.decode(data, mimeType: "image/png", maxSize: 1)?.pixels)
        XCTAssertEqual(Array(small.bytes), [192, 128, 128, 192])
    }
}

extension LayoutTests {
    @MainActor
    func testLinkPaintAndContinuousUnderline() throws {
        let book = try LayoutBook(["""
            <html xmlns="http://www.w3.org/1999/xhtml"><head><style>
            a:link { color:#000; text-decoration:none }
            a:hover { color:red; text-decoration:underline }
            a:active { color:green; text-decoration-line:none }
            a:visited { color:purple; text-decoration:none }
            </style></head><body><p><a id="dest" href="next.xhtml"><b>1.6 </b><span
            style="font-size: 145%; font-family:monospace">History</span></a></p></body></html>
            """], standalone: true)
        let chapter = try book.chapter(at: 0)
        let anchor = try XCTUnwrap(chapter.element(withFragment: "dest"))
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 600, height: 500), appearance: .init(columns: .single)))
        var page = EBookNativePage(layout: layout, index: 0)
        func inspect() throws -> (lines: [CGRect], red: Double) {
            let frame = try XCTUnwrap(EBookTextPageSnapshot(page))
            let commands = try XCTUnwrap(frame.surface.artwork.hbAtlas).commands
            var lines = [CGRect]()
            var reds = [Double]()
            for command in commands {
                switch command {
                case .text(_, let color): reds.append(color.components.x)
                case .fillPath(_, let path):
                    if path.count == 5, case .move(let start) = path[0], case .line(let end) = path[2] {
                        lines.append(CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y))
                    }
                default: break
                }
            }
            return (lines, try XCTUnwrap(reds.first))
        }
        let normal = try inspect()
        XCTAssertTrue(normal.lines.isEmpty)
        XCTAssertEqual(normal.red, 0)
        page.linkState.hoveredPath = anchor.path
        let hovered = try inspect()
        XCTAssertEqual(hovered.red, 1)
        XCTAssertGreaterThanOrEqual(hovered.lines.count, 2)
        XCTAssertEqual(Set(hovered.lines.map(\.minY)).count, 1)
        XCTAssertEqual(Set(hovered.lines.map(\.height)).count, 1)
        page.linkState.activePath = anchor.path
        XCTAssertTrue(try inspect().lines.isEmpty)
        page.linkState = .init()
        page.linkState.visited.insert(try XCTUnwrap(anchor.link))
        XCTAssertGreaterThan(try inspect().red, 0)
    }

    @MainActor
    func testPBRT4MetalHighlightColors() async throws {
        guard let path = ProcessInfo.processInfo.environment["EBOOK_PBRT4_FIXTURE"] else {
            throw XCTSkip("Set EBOOK_PBRT4_FIXTURE to the fourth edition EPUB")
        }
        let book = try FileLayoutBook(source: .archive(Archive(file: URL(fileURLWithPath: path))),
                                      paths: ["OEBPS/chapter001.xhtml"])
        let chapter = try book.chapter(at: 0)
        let layout = try EBookLayout(package: book, chapter: chapter,
            configuration: .init(viewport: .init(width: 710, height: 900), appearance: .init(columns: .single)))
        let source = chapter.text.string as NSString
        let start = try XCTUnwrap(Range(source.range(of: "The PBRTOptions class stores")))
        let remaining = NSRange(location: start.upperBound, length: source.length - start.upperBound)
        let end = try XCTUnwrap(Range(source.range(of: "parallelization of pbrt.", options: [], range: remaining)))
        let range = start.lowerBound..<end.upperBound
        let page = try XCTUnwrap(layout.pageIndex(forLogicalOffset: range.lowerBound))
        let bands = layout.highlightBands(for: range, onPage: page)
        XCTAssertGreaterThan(bands.count, 1)
        XCTAssertEqual(layout.pageIndex(forLogicalOffset: range.upperBound - 1), page)
        let bounds = bands.reduce(CGRect.null) { $0.union($1.rect.platformRect) }
        let crop = bounds.applying(CGAffineTransform(scaleX: 2, y: 2)).integral
            .insetBy(dx: -1, dy: -1).applying(CGAffineTransform(scaleX: 0.5, y: 0.5))
        let metal = FixedPageMetalRenderer(renderer: try MVGRenderer(device: XCTUnwrap(MTLCreateSystemDefaultDevice())))
        let renderer = EBookTextPageRenderer(system: { _ in throw CocoaError(.featureUnsupported) }, mvg: metal.render)
        let fills = LayoutDecoration.Color.allCases.map { ($0, LayoutDecoration.Style.highlight) }
        for (color, style) in fills + [(.yellow, .underline)] {
            let mark = EBookLayout.Highlight(markID: "saved", range: range, color: color, style: style)
            let native = EBookNativePage(layout: layout, index: page, highlights: [mark])
            let snapshot = try XCTUnwrap(EBookTextPageSnapshot(native, crop: crop, pixelsPerPoint: 2))
            let result = try await renderer.render(snapshot)
            guard case .mvg = result.path else { return XCTFail("Expected Metal") }
            let bytes = try rgba(result.output)
            let full = try XCTUnwrap(EBookTextPageSnapshot(native, pixelsPerPoint: 2))
            let rendered = try await renderer.render(full)
            guard case .mvg = rendered.path else { return XCTFail("Expected Metal") }
            let pixels = crop.applying(CGAffineTransform(scaleX: 2, y: 2))
            let reference = try rgba(XCTUnwrap(rendered.output.cropping(to: pixels)))
            // Translating the clip can round a few antialiased edge channels differently.
            XCTAssertEqual(bytes.count, reference.count)
            var changed = 0
            var maximum = 0
            for (a, b) in zip(bytes, reference) where a != b {
                changed += 1
                maximum = max(maximum, abs(Int(a) - Int(b)))
            }
            XCTAssertLessThanOrEqual(maximum, 1)
            XCTAssertLessThan(changed, bytes.count / 10_000)
            let expected = (style == .underline ? LayoutDecoration.underlineInk : color.highlightBackground(theme: .light)).channels
            let rgb = [expected.x, expected.y, expected.z].map { Int(($0 * 255).rounded()) }
            for band in bands {
                let rect = band.rect.platformRect.offsetBy(dx: -crop.minX, dy: -crop.minY)
                var matching = 0
                for y in Int(ceil(rect.minY * 2))..<Int(rect.maxY * 2) {
                    for x in Int(ceil(rect.minX * 2))..<Int(rect.maxX * 2) {
                        let offset = (y * result.output.width + x) * 4
                        if (0..<3).allSatisfy({ abs(Int(bytes[offset + $0]) - rgb[$0]) <= 1 }) { matching += 1 }
                    }
                }
                XCTAssertGreaterThan(matching, Int(rect.width * 2), "\(style) \(color) at \(rect)")
            }
        }
    }

    func testHighlightPaletteAndUnderline() throws {
        let swatches = LayoutDecoration.Color.allCases.map { $0.epubColor().channels }
        let rgb = swatches.map { c in [c.x, c.y, c.z].map { Int(($0 * 255).rounded()) } }
        XCTAssertEqual(rgb, [[239, 208, 57], [153, 220, 130], [149, 185, 255], [255, 155, 180], [197, 175, 251]])
        let green = LayoutDecoration.Color.green
        let fills = LayoutDecoration.Color.allCases.map { $0.highlightBackground(theme: .light).channels }
        let colors = (fills + [LayoutDecoration.underlineInk.channels]).map { c in
            [c.x, c.y, c.z].map { Int(($0 * 255).rounded()) }
        }
        XCTAssertEqual(colors, [[255, 219, 0], [131, 223, 118], [141, 184, 255],
                                [255, 147, 180], [202, 171, 255], [255, 59, 51]])
        XCTAssertLessThan(green.highlightBackground(theme: .dark).channels.w, 0.5)
        let book = try LayoutBook(["<p>Underline</p>"])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 500, height: 300), appearance: .init(columns: .single)))
        let mark = EBookLayout.Highlight(markID: "line", range: 0..<9, color: green, style: .underline)
        let snapshot = try XCTUnwrap(EBookTextPageSnapshot(.init(layout: layout, index: 0, highlights: [mark])))
        let bar = try XCTUnwrap(snapshot.highlightBoxes.first?.first)
        XCTAssertEqual(bar.height, 2, accuracy: 0.001)
        XCTAssertGreaterThan(bar.width, bar.height)
    }

    func testReadAloudBandsAcrossMixedChineseAndNumbers() throws {
        let book = try LayoutBook(["""
        <p style="line-height: 1.6">他仍住在<span style="font-size: 80%"> 1958 </span>年花 $31,500 买下的房里。<br/>Next line</p>
        """])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 800, height: 300), appearance: .init(columns: .single)))
        let text = layout.chapter.text.string as NSString
        let sentence = 0..<NSMaxRange(text.range(of: "。"))
        let bands = layout.highlightBands(for: sentence, onPage: 0)
        XCTAssertEqual(bands.count, 1)
        let first = try XCTUnwrap(bands.first).rect
        for phrase in ["1958", "$31,500", "年花"] {
            let match = text.range(of: phrase)
            let range = match.location..<NSMaxRange(match)
            let speech = EBookLayout.Highlight.readingAloud(range)
            XCTAssertNil(speech.markID)
            XCTAssertEqual(speech.color, .blue)
            XCTAssertNotEqual(speech, .init(markID: nil, range: range, color: .blue))
            let snapshot = try XCTUnwrap(EBookTextPageSnapshot(.init(layout: layout, index: 0, highlights: [speech])))
            let box = try XCTUnwrap(snapshot.highlightBoxes.first?.first)
            XCTAssertEqual(box.minY, first.minY, accuracy: 0.001)
            XCTAssertEqual(box.maxY, first.maxY, accuracy: 0.001)
            XCTAssertLessThan(box.width, first.width)
        }
        for range in [sentence, 0..<text.length] {
            let page = EBookNativePage(layout: layout, index: 0, highlights: [.readingAloud(range)])
            let snapshot = try XCTUnwrap(EBookTextPageSnapshot(page))
            XCTAssertEqual(snapshot.highlightBoxes, [layout.highlightBands(for: range, onPage: 0).map(\.rect)])
        }
    }

    func testHighlightBandsRespectLinesAndMixedFonts() throws {
        let book = try LayoutBook(["""
        <p style="line-height: 1.6">Start <span style="font-size: 125%; font-family: monospace">Code</span> end<br/>Next line</p>
        """])
        let layout = try EBookLayout(package: book, chapter: book.chapter(at: 0),
            configuration: .init(viewport: .init(width: 500, height: 300), appearance: .init(columns: .single)))
        let text = layout.chapter.text.string as NSString
        let all = 0..<text.length
        let cells = layout.selectionRects(for: all, onPage: 0)
        let bands = layout.highlightBands(for: all, onPage: 0)
        XCTAssertEqual(bands.count, 2)
        let first = try XCTUnwrap(bands.first)
        XCTAssertGreaterThan(first.radius, 0)
        XCTAssertLessThan(first.rect.maxY, try XCTUnwrap(bands.last).rect.minY)
        for word in ["Start", "Code", "end"] {
            let match = text.range(of: word)
            let range = match.location..<NSMaxRange(match)
            let raw = try XCTUnwrap(layout.selectionRects(for: range, onPage: 0).first)
            let band = try XCTUnwrap(layout.highlightBands(for: range, onPage: 0).first)
            XCTAssertEqual(band.rect.minY, first.rect.minY)
            XCTAssertEqual(band.rect.maxY, first.rect.maxY)
            XCTAssertEqual(band.rect.minX, raw.minX, accuracy: 0.001)
            XCTAssertEqual(band.rect.maxX, raw.maxX, accuracy: 0.001)
            XCTAssertGreaterThan(band.rect.height, raw.height)
        }
        let mark = EBookLayout.Highlight(markID: "saved", range: all, color: .green)
        let page = EBookNativePage(layout: layout, index: 0, highlights: [mark])
        let snapshot = try XCTUnwrap(EBookTextPageSnapshot(page))
        XCTAssertEqual(snapshot.highlightBoxes, [bands.map(\.rect)])
        let underline = EBookLayout.Highlight(markID: "saved", range: all, color: .green, style: .underline)
        let underlined = try XCTUnwrap(EBookTextPageSnapshot(.init(layout: layout, index: 0, highlights: [underline])))
        let strokes = try XCTUnwrap(underlined.highlightBoxes.first)
        XCTAssertEqual(strokes.count, bands.count)
        for (stroke, band) in zip(strokes, bands) {
            XCTAssertEqual(stroke.minX, band.rect.minX, accuracy: 0.001)
            XCTAssertEqual(stroke.maxX, band.rect.maxX, accuracy: 0.001)
            XCTAssertEqual(stroke.maxY, band.rect.maxY, accuracy: 0.001)
            XCTAssertGreaterThan(stroke.height, 0)
            XCTAssertLessThanOrEqual(stroke.height, 2.5)
        }
        XCTAssertEqual(layout.selectionRects(for: all, onPage: 0), cells)
        XCTAssertTrue(layout.highlightBands(for: 0..<0, onPage: 0).isEmpty)
        XCTAssertTrue(layout.highlightBands(for: all, onPage: -1).isEmpty)
    }
}
