import GraphicsCore
import EBookStyles
import XCTest
@_spi(Reader) import EBook

// These tests intentionally have no viewport or SVG renderer. Reader integration
// tests cover the renderer's own vocabulary and the resulting page geometry.
private enum TextOnly: ChapterStyleSupport {
    static let formulaLabel = "Formula"
    static let additionalProperties = Set<String>()
    static func viewport(_ chapter: ParsedChapter, embeddedSVG: Bool) -> Size2D? { nil }
    static func objectImageProbe(_ publication: any ChapterResources) -> ((EBookReference) -> Bool)? { nil }
    static func supportsPathSize(_ value: String) -> Bool { false }
    static func supportsPath(_ value: String) -> Bool { false }
    static func supportsPaintOrder(_ value: String) -> Bool { false }
    static func supportsPointerEvents(_ value: String) -> Bool { false }
    static func supportsObjectPlacement(_ value: String, property: String) -> Bool { false }
    static func supportsShadow(_ value: String) -> Bool { false }
    static func supportsBackground(_ property: String, _ value: String) -> Bool { false }
    static func supportsSampling(_ value: String) -> Bool { false }
    static func clipValue(_ value: String) -> String? { nil }
    static func isShorthand(_ property: String) -> Bool { false }
    static func isFlexProperty(_ property: String) -> Bool { false }
    static func expand(_ property: String, value: String, pending: Bool) -> [String: String] { [property: value] }
}

private struct Revision: ChapterResources {
    let externalStyleCache: EBookCSS.RuleCache? = .init()
    let weight: String

    func styleResource(_ href: String, from source: String) -> EBookReference? {
        EBookReference(href: href, from: source)
    }

    func stylesheet(for reference: EBookReference, limit: Int) throws -> String? {
        guard reference.path == "OPS/style.css" else { return nil }
        return "p { font-weight: normal } body > p.lead { --weight: \(weight); font-weight: var(--weight) }"
    }
}

private func makeChapter(_ index: Int, text: String = "A😀中文") throws -> ParsedChapter {
    let markup = """
    <html xmlns="http://www.w3.org/1999/xhtml">
        <head><link rel="stylesheet" href="style.css"/></head>
        <body><p class="lead" id="start">\(text)</p></body>
    </html>
    """
    var builder = EBookChapterBuilder(support: TextOnly.self, reference: .init(path: "OPS/text.xhtml"))
    try builder.read(Markup.read(Data(markup.utf8)), publicationLanguage: "zh")
    return builder.finish(spineIndex: index, packageSteps: [.init(index: 6), .init(index: 2)], imagePage: nil)
}

final class ChapterTests: XCTestCase {
    func testLinkStatesAndSpecificity() throws {
        let chapter = try makeChapter(0, text: """
        <a id="marker"/><a id="dest" href="next.xhtml"><span id="label">Chapter</span></a>
        """)
        let marker = try XCTUnwrap(chapter.element(withFragment: "marker"))
        let anchor = try XCTUnwrap(chapter.element(withFragment: "dest"))
        let label = try XCTUnwrap(chapter.element(withFragment: "label"))
        let css = EBookCSS(sources: ["""
            a:link, a:visited, a:active { text-decoration:none }
            a:link { color:black }
            a:visited { color:purple }
            a:hover { color:red }
            a:active { color:green }
            a:any-link > span { font-weight:bold }
            a { color:blue }
            """], chapter: chapter)
        XCTAssertNil(css.declarations(for: marker)["text-decoration"])
        XCTAssertEqual(css.declarations(for: anchor)["text-decoration"], "none")
        XCTAssertEqual(css.declarations(for: anchor)["color"], "black")
        XCTAssertEqual(css.declarations(for: label)["font-weight"], "bold")
        var state = EBookCSS.LinkState()
        state.visited.insert(try XCTUnwrap(anchor.link))
        XCTAssertEqual(css.interacting(state).declarations(for: anchor)["color"], "purple")
        state.hoveredPath = label.path
        XCTAssertEqual(css.interacting(state).declarations(for: anchor)["color"], "red")
        state.activePath = anchor.path
        XCTAssertEqual(css.interacting(state).declarations(for: anchor)["color"], "green")
        XCTAssertEqual(css.declarations(for: anchor)["color"], "black")
    }

    func testCascadeAcrossOriginalSiblingsAndInlineStyle() throws {
        let chapter = try makeChapter(0, text: """
        first</p><p hidden="hidden">second</p><p id="last" style="color: red">third
        """)
        let last = try XCTUnwrap(chapter.element(withFragment: "last"))
        let css = EBookCSS(sources: ["""
            @namespace h url("http://www.w3.org/1999/xhtml");
            @media screen {
                h|p[hidden] + h|p:nth-child(2 of :not([hidden])) {
                    --paint: blue; color: var(--paint) ! important;
                }
            }
            p:unsupported { display: none }
            """], chapter: chapter)
        let result = css.declarations(for: last)
        XCTAssertEqual(result["color"], "blue")
        XCTAssertNil(result["display"])
        XCTAssertEqual(css.declarations(for: last, instanceRoot: last.path)["color"], "red")
    }

    func testSelectorsSourceOffsetsAndRevisionIsolation() throws {
        let first = Revision(weight: "600")
        let replacement = Revision(weight: "800")
        let chapter = try makeChapter(0)
        let element = try XCTUnwrap(chapter.element(withFragment: "start"))
        for revision in [first, replacement, first] {
            let css = EBookCSS(chapter: chapter, publication: revision)
            XCTAssertEqual(css.declarations(for: element)["font-weight"], revision.weight)
        }
        XCTAssertEqual(chapter.text.string, "A😀中文")
        XCTAssertNil(chapter.selector(for: 2..<3))
        let cfi = try XCTUnwrap(chapter.selector(for: 1..<5))
        XCTAssertEqual(chapter.logicalRange(for: cfi), 1..<5)
    }

    func testParsedChapterLRUAndAdmission() throws {
        let cache = EBookParsedChapters()
        for index in 0..<4 { cache.insert(try makeChapter(index), sourceBytes: 128) }
        XCTAssertNotNil(cache.chapter(at: 0))
        cache.insert(try makeChapter(4), sourceBytes: 128)
        XCTAssertNil(cache.chapter(at: 1))
        XCTAssertNotNil(cache.chapter(at: 0))
        cache.insert(try makeChapter(5), sourceBytes: 512 * 1024 + 1)
        XCTAssertNil(cache.chapter(at: 5))
        XCTAssertNil(EBookParsedChapters().chapter(at: 0))
    }

    @MainActor
    func testSharedReadsAndClose() async throws {
        var reads = 0
        let loader = EBookChapterLoader { index in
            reads += 1
            await Task.yield()
            return try makeChapter(index)
        }
        async let a = loader.chapter(at: 0)
        async let b = loader.chapter(at: 0)
        let pair = try await (a, b)
        XCTAssertEqual(pair.0.text.string, pair.1.text.string)
        XCTAssertEqual(reads, 1)
        loader.close()
        do {
            _ = try await loader.chapter(at: 0)
            XCTFail("Closed publication returned stale content")
        } catch is CancellationError {}
        let replacement = EBookChapterLoader { try makeChapter($0, text: "Updated") }
        let chapter = try await replacement.chapter(at: 0)
        XCTAssertEqual(chapter.text.string, "Updated")
        replacement.close()
    }

    func testNewRevisionAtSameURL() throws {
        // Two OCF entries with identical paths and lengths but different text.
        let files = [
            "UEsDBBQAAAAAAAAAIQCLB8slJgAAACYAAAAKAAAAdGV4dC54aHRtbDxodG1sPjxib2R5PjxwPmZpcnN0PC9wPjwvYm9keT48L2h0bWw+UEsBAhQDFAAAAAAAAAAhAIsHyyUmAAAAJgAAAAoAAAAAAAAAAAAAAIABAAAAAHRleHQueGh0bWxQSwUGAAAAAAEAAQA4AAAATgAAAAAA",
            "UEsDBBQAAAAAAAAAIQD8EteWJgAAACYAAAAKAAAAdGV4dC54aHRtbDxodG1sPjxib2R5PjxwPm90aGVyPC9wPjwvYm9keT48L2h0bWw+UEsBAhQDFAAAAAAAAAAhAPwS15YmAAAAJgAAAAoAAAAAAAAAAAAAAIABAAAAAHRleHQueGh0bWxQSwUGAAAAAAEAAQA4AAAATgAAAAAA"
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let resource = ChapterModel.Resource(id: "chapter", reference: .init(path: "text.xhtml"),
                                             mediaType: "application/xhtml+xml", properties: [], fallbackID: nil)
        for (bytes, expected) in zip(files, ["first", "other"]) {
            try XCTUnwrap(Data(base64Encoded: bytes)).write(to: url, options: .atomic)
            let archive = try Archive(file: url)
            let cache = EBookParsedChapters()
            let chapter = try archive.parseChapter(at: 0, resource: resource, steps: [.init(index: 2)],
                                                   language: nil, fixed: false, fixedPageSize: nil,
                                                   publication: Revision(weight: "400"), support: TextOnly.self,
                                                   cache: cache)
            XCTAssertEqual(chapter.text.string, expected)
            XCTAssertEqual(cache.chapter(at: 0)?.text.string, expected)
        }
    }

    @MainActor
    func testCloseWhileReading() async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let loader = EBookChapterLoader { index in
            signal.yield()
            for await _ in gate { break }
            return try makeChapter(index)
        }
        let pending = Task { try await loader.chapter(at: 0) }
        for await _ in started { break }
        loader.close()
        release.finish()
        signal.finish()
        do {
            _ = try await pending.value
            XCTFail("A pending read escaped a closed revision")
        } catch is CancellationError {}
    }
}
