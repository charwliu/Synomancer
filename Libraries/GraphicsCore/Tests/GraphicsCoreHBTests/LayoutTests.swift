import GraphicsCore
@_spi(SVGLayout) @_spi(PDFText) import GraphicsCoreHB
@_spi(PDFText) import GraphicsCoreHBCG
import XCTest

final class LayoutTests: XCTestCase {
    private func request(_ orientation: WritingOrientation = .horizontal) throws -> FontRequest {
        try FontRequest(descriptor: FontDescriptor(families: ["Helvetica", "SF Arabic"]),
                        size: 20, style: .normal, language: nil, script: nil,
                        features: FontFeatures([:]), orientation: orientation)
    }

    private func whole(_ text: String) throws -> GraphicsCore.TextRange {
        try TextIndexMap(text).range(0..<text.utf16.count, in: .utf16)
    }

    private func fonts() throws -> HBFonts {
        let urls = ["Helvetica.ttc", "SFArabic.ttf"].map { URL(fileURLWithPath: "/System/Library/Fonts/" + $0) }
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            throw XCTSkip("Requires macOS Helvetica and SF Arabic font files")
        }
        return try HBFonts(files: urls)
    }

    func testSVGRowPreservesWhitespaceAndUTF16Offsets() throws {
        let fonts = try fonts()
        let input = try TextIndexMap("🙂 A B !").range(2..<7, in: .utf16)
        let style = try HBTextStyle(font: request())
        let row = try fonts.shapeLine(input, defaultStyle: style, spans: [])
        XCTAssertEqual(row.mapping.coverage, input)
        XCTAssertEqual(row.mapping.clusters.map { $0.source.bounds.lowerBound }, [2, 3, 4, 5, 6])
        let justified = try fonts.shapeLine(input, defaultStyle: style, spans: [], justifiedTo: row.advance + 24)
        XCTAssertEqual(justified.advance, row.advance + 24, accuracy: 0.01)
        XCTAssertEqual(justified.mapping.coverage, input)
    }

    func testArabicPDFClusterSourceOrder() throws {
        let file = URL(fileURLWithPath: "/System/Library/Fonts/GeezaPro.ttc")
        guard FileManager.default.fileExists(atPath: file.path) else { throw XCTSkip("Requires Geeza Pro") }
        let fonts = try HBFonts(files: [file])
        let source = TextIndexMap("🙂لا سَّ")
        let input = try source.range(2..<source.text.utf16.count, in: .utf16)
        for unit in [TextIndexUnit.utf8, .utf16, .unicodeScalar] {
            let blob = try fonts.shape(source.convert(input, to: unit), request: request())
            let mapping = try XCTUnwrap(blob.mapping)
            let ligature = try XCTUnwrap(mapping.clusters.first { $0.source.bounds.lowerBound == mapping.coverage.bounds.lowerBound })
            XCTAssertEqual(ligature.glyphRange.count, 1)
            let id = blob.runs[ligature.runIndex].font
            let letters = try XCTUnwrap(fonts.arabicPDFGlyphs(for: ligature.source, in: id))
            XCTAssertEqual(letters.count, 2)
            let marked = try XCTUnwrap(mapping.clusters.last { $0.source.bounds.upperBound == mapping.coverage.bounds.upperBound })
            let marks = try XCTUnwrap(fonts.arabicPDFGlyphs(for: marked.source, in: id))
            XCTAssertEqual(marks.count, 3)
            XCTAssertTrue(marks.dropFirst().allSatisfy { $0.advanceInEm == 0 })
            let lam = try XCTUnwrap(fonts.arabicPDFGlyphs(for: whole("ل"), in: id)?.first)
            let alef = try XCTUnwrap(fonts.arabicPDFGlyphs(for: whole("ا"), in: id)?.first)
            XCTAssertEqual(letters.map { $0.id }, [lam.id, alef.id])
            let reversedMarks = try XCTUnwrap(fonts.arabicPDFGlyphs(for: whole("سَّ"), in: id))
            XCTAssertEqual(marks.dropFirst().map { $0.id }, reversedMarks.dropFirst().reversed().map { $0.id })
            XCTAssertNil(try fonts.arabicPDFGlyphs(for: whole("Latin"), in: id))
        }
    }

    func testPDFUsesSelectedFaceOfEmbeddedCollection() throws {
        let file = URL(fileURLWithPath: "/System/Library/Fonts/Helvetica.ttc")
        guard FileManager.default.fileExists(atPath: file.path) else { throw XCTSkip("Requires Helvetica") }
        let embedded = try HBFonts(files: [], embedded: [Data(contentsOf: file)])
        let other = try fonts()
        var names = Set<String>()
        for id in embedded.fonts {
            let font = try XCTUnwrap(embedded.graphicsFont(id))
            names.insert(try XCTUnwrap(font.postScriptName) as String)
            XCTAssertNil(other.graphicsFont(id))
        }
        XCTAssertTrue(names.contains("Helvetica"))
        XCTAssertTrue(names.contains("Helvetica-Bold"))
    }

    func testEmbeddedFontData() throws {
        let file = URL(fileURLWithPath: "/System/Library/Fonts/Helvetica.ttc")
        guard FileManager.default.fileExists(atPath: file.path) else { throw XCTSkip("Requires Helvetica") }
        let embedded = try HBFonts(files: [], embedded: [Data(contentsOf: file)])
        let input = try whole("office")
        let glyphs = try embedded.shape(input, request: request()).runs.flatMap(\.glyphs)
        XCTAssertFalse(glyphs.isEmpty)
        let reference = try HBFonts(files: [file]).shape(input, request: request()).runs.flatMap(\.glyphs)
        XCTAssertEqual(glyphs.map(\.id), reference.map(\.id))
        XCTAssertThrowsError(try HBFonts(files: [], embedded: [Data()]))
        XCTAssertThrowsError(try HBFonts(files: [], embedded: [Data("invalid".utf8)]))
    }

    func testVisualOrderAndFallback() throws {
        let fonts = try fonts()
        let source = TextIndexMap("🙂aبج12z")
        for unit in [TextIndexUnit.utf8, .utf16, .unicodeScalar] {
            let span = try source.convert(source.range(2..<8, in: .utf16), to: unit)
            let blob = try fonts.shape(span, request: request())
            let map = try XCTUnwrap(blob.mapping)
            XCTAssertEqual(map.coverage, span)
            XCTAssertEqual(try map.clusters.map { try source.convert($0.source, to: .utf16).bounds.lowerBound },
                           [2, 5, 6, 4, 3, 7])
            XCTAssertGreaterThan(Set(blob.runs.map(\.font)).count, 1)
            XCTAssertFalse(blob.runs.flatMap(\.glyphs).contains { $0.id.value == 0 })
            XCTAssertEqual(map.carets.count, 12)
            let boundary = try source.convert(source.range(3..<3, in: .utf16), to: unit)
            let stops = map.carets.filter { $0.point == boundary }
            XCTAssertEqual(stops.count, 2)
            XCTAssertNotEqual(stops.first?.position, stops.last?.position)
            let last = try XCTUnwrap(blob.runs.last?.glyphs.first)
            XCTAssertEqual(last.position.x, blob.runs.dropLast().flatMap(\.glyphs).reduce(0) { $0 + $1.advance.x },
                           accuracy: 0.001)
        }
    }

    func testWordWrapAndHardBreaks() throws {
        let fonts = try fonts()
        let word = try fonts.layout(whole("ab"), request: request(), extent: 500)[0].advance
        let tight = try fonts.layout(whole("ab ab"), request: request(), extent: word)
        XCTAssertEqual(tight.map(\.consumed.bounds), [0..<3, 3..<5])
        XCTAssertEqual(tight.map(\.mapping.coverage.bounds), [0..<2, 3..<5])
        let prefix = try fonts.layout(whole("ab c"), request: request(), extent: 500)[0].advance
        let lines = try fonts.layout(whole("ab cd\r\n\nZ\n"), request: request(),
                                     extent: prefix, alignment: .center, lineSpacing: 3)
        XCTAssertEqual(lines.map(\.consumed.bounds), [0..<3, 3..<7, 7..<8, 8..<10, 10..<10])
        XCTAssertEqual(lines.map(\.mapping.coverage.bounds), [0..<3, 3..<5, 7..<7, 8..<9, 10..<10])
        XCTAssertEqual(lines[0].origin.x, (prefix - lines[0].advance) / 2, accuracy: 0.001)
        XCTAssertGreaterThan(lines[1].origin.y, lines[0].origin.y)
        XCTAssertEqual(lines.last?.mapping.carets.count, 1)
    }

    func testGraphemeGeometryAndColumns() throws {
        let fonts = try fonts()
        let input = try whole("e\u{301}b")
        let lines = try fonts.layout(input, request: request(.verticalRightToLeft), extent: 1)
        XCTAssertEqual(lines.map(\.consumed.bounds), [0..<2, 2..<3])
        XCTAssertLessThan(lines[1].origin.x, lines[0].origin.x)
        let line = lines[0]
        XCTAssertEqual(line.mapping.carets.map(\.point.bounds.lowerBound), [0, 2])
        XCTAssertEqual(try line.selection(input).first?.range.bounds, 0..<2)
        XCTAssertEqual(try line.hitTest(Point2D(x: 0, y: line.advance * 0.9), nearest: false)?.caret.point.bounds,
                       2..<2)
        XCTAssertNil(try line.hitTest(Point2D(x: 200, y: 0), nearest: false))
        XCTAssertThrowsError(try line.carets(at: whole("")))
        XCTAssertThrowsError(try fonts.layout(input.source.range(1..<3, in: .utf16), request: request(), extent: 50))
        XCTAssertThrowsError(try fonts.layout(input, request: request(), extent: .nan))
    }

    func testChinesePunctuationAndVerticalFallback() throws {
        let urls = ["Helvetica.ttc", "Hiragino Sans GB.ttc"].map { URL(fileURLWithPath: "/System/Library/Fonts/" + $0) }
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            throw XCTSkip("Requires macOS CJK font files")
        }
        let fonts = try HBFonts(files: urls)
        let lines = try fonts.layout(whole("甲乙，丙"), request: request(), extent: 41)
        XCTAssertEqual(lines.map(\.consumed.bounds), [0..<1, 1..<3, 3..<4])
        let vertical = try fonts.layout(whole("A甲"), request: request(.verticalLeftToRight), extent: 200)[0]
        XCTAssertEqual(vertical.blob.runs.count, 2)
        let second = try XCTUnwrap(vertical.blob.runs.last?.glyphs.first)
        let alone = try fonts.shape(whole("甲"), request: request(.verticalLeftToRight))
        let origin = try XCTUnwrap(alone.runs.first?.glyphs.first)
        XCTAssertEqual(second.position.y - origin.position.y, vertical.blob.runs[0].glyphs[0].advance.y,
                       accuracy: 0.001)
    }

    func testExplicitDirectionAndParagraphContext() throws {
        let fonts = try fonts()
        let input = try whole("ab cd")
        let rtl = try fonts.layout(input, request: request(), extent: 500, direction: .rightToLeft)
        XCTAssertEqual(rtl[0].mapping.clusters.map(\.source.bounds.lowerBound), [0, 1, 2, 3, 4])
        let mixed = try whole("اب 12 34")
        let width = try fonts.layout(whole("12 "), request: request(), extent: 200)[0].advance
        let rows = try fonts.layout(mixed, request: request(), extent: width + 0.1)
        let digits = try XCTUnwrap(rows.first { $0.consumed.bounds == 3..<6 })
        XCTAssertEqual(digits.mapping.clusters.map(\.source.bounds.lowerBound), [5, 3, 4])
    }
}
