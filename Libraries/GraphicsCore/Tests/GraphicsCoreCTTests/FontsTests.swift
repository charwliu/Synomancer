import CoreText
import GraphicsCore
import GraphicsCoreCT
import XCTest

final class FontsTests: XCTestCase {
    private func request(_ families: [String] = ["Helvetica"], face: String? = nil, weight: Double = 400,
                         axes: [String: Double] = [:], features: [String: Int] = [:],
                         orientation: WritingOrientation = .horizontal) throws -> FontRequest {
        try FontRequest(descriptor: FontDescriptor(families: families, face: face, weight: weight, variations: axes),
                        size: 24, style: .normal, language: nil, script: nil, features: FontFeatures(features),
                        orientation: orientation)
    }

    private func whole(_ string: String) throws -> GraphicsCore.TextRange {
        try TextIndexMap(string).range(0..<string.utf8.count, in: .utf8)
    }

    func testRegistryAndIsolation() throws {
        let registry = CoreTextFonts.makeRegistry()
        let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        let id = try registry.identify(font)
        XCTAssertEqual(try registry.identify(font), id)
        let snapshot = try registry.freeze([id])
        let metrics = try snapshot.face(id).metrics
        XCTAssertEqual(metrics.unitsPerEm, Int(CTFontGetUnitsPerEm(font)))
        XCTAssertEqual(metrics.ascent, CTFontGetAscent(font) / 24)
        let other = CoreTextFonts.makeRegistry()
        XCTAssertThrowsError(try other.freeze([id])) { XCTAssertEqual($0 as? FontError, .wrongScope) }
        XCTAssertThrowsError(try snapshot.face(other.identify(font)))
        XCTAssertThrowsError(try registry.freeze([FontID(scope: registry.scope, instance: .zero)]))
        let regular = try registry.resolve(request(["UnknownGraphicsCoreFace", "Helvetica"]))
        XCTAssertEqual(regular.id, try registry.resolve(request()).id)
        XCTAssertNotEqual(regular.id, try registry.resolve(request(weight: 700)).id)
        XCTAssertThrowsError(try registry.resolve(request(face: "NoSuchStyle")))
        XCTAssertThrowsError(try registry.resolve(request(axes: ["bad!": 1])))
        XCTAssertThrowsError(try registry.resolve(request(["UnknownGraphicsCoreFace"])))
    }

    func testFontData() throws {
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        let url = try XCTUnwrap(CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL)
        let data = try Data(contentsOf: url)
        let registry = CoreTextFonts.makeRegistry()
        let bytes = Array(data)
        let id = try registry.register(bytes: bytes, faceIndex: 0)
        XCTAssertEqual(id, try registry.register(bytes: bytes, faceIndex: 0))
        XCTAssertGreaterThan(try registry.freeze([id]).face(id).metrics.unitsPerEm, 0)
        XCTAssertThrowsError(try registry.register(bytes: bytes, faceIndex: .max))
        XCTAssertThrowsError(try registry.register(bytes: [], faceIndex: 0))
        XCTAssertThrowsError(try registry.register(bytes: [1, 2, 3], faceIndex: 0))
    }

    func testRetainedOutlineAndBitmap() throws {
        let snapshot = try CoreTextFonts.makeRegistry().makeExtractor().shape(whole("A "), request: request())
        let run = try XCTUnwrap(snapshot.runs.first)
        let glyph = try XCTUnwrap(run.glyphs.first).id
        let path = try XCTUnwrap(snapshot.fonts.outline(glyph, in: run.font))
        let measure = try PathMeasure(path, tolerance: 0.001)
        XCTAssertLessThan(measure.bounds.origin.y, -0.4)
        XCTAssertLessThan(measure.bounds.size.height, 1.1)
        XCTAssertEqual(try snapshot.fonts.outline(glyph, in: run.font), path)
        let space = try XCTUnwrap(run.glyphs.last).id
        XCTAssertEqual(try snapshot.fonts.outline(space, in: run.font), [])
        let mask = try snapshot.fonts.bitmap(glyph, in: run.font, pixelsPerEm: 40)
        XCTAssertEqual(mask.format, .alpha8)
        XCTAssertTrue(mask.bytes.contains { $0 > 128 })
        XCTAssertThrowsError(try snapshot.fonts.bitmap(glyph, in: run.font, pixelsPerEm: .infinity))
        XCTAssertThrowsError(try snapshot.fonts.outline(GraphicsCore.GlyphID(0), in: run.font))
    }

    func testFallbackAndColor() throws {
        let registry = CoreTextFonts.makeRegistry()
        let input = try whole("A汉🙂👨‍👩‍👧‍👦e\u{301}")
        let matches = try registry.match(input, request: request())
        XCTAssertGreaterThan(Set(matches.map { $0.face.id }).count, 1)
        var end = 0
        for match in matches {
            XCTAssertEqual(match.range.bounds.lowerBound, end)
            end = match.range.bounds.upperBound
            let point = try input.source.range(end..<end, in: .utf8)
            XCTAssertEqual(try input.source.caret(at: point, affinity: .upstream), point)
        }
        XCTAssertEqual(end, input.bounds.upperBound)
        let snapshot = try registry.makeExtractor().shape(whole("🙂"), request: request())
        let run = try XCTUnwrap(snapshot.runs.first)
        let glyph = try XCTUnwrap(run.glyphs.first).id
        XCTAssertNil(try snapshot.fonts.outline(glyph, in: run.font))
        let image = try snapshot.fonts.bitmap(glyph, in: run.font, pixelsPerEm: 64)
        XCTAssertEqual(image.format, .premultipliedSRGBA8)
        XCTAssertTrue(stride(from: 0, to: image.bytes.count, by: 4).contains {
            image.bytes[$0] != image.bytes[$0 + 2] && image.bytes[$0 + 3] > 0
        })
        XCTAssertThrowsError(try registry.match(whole("\u{10FFFF}"), request: request()))
    }

    func testFragmentAndBidi() throws {
        let source = TextIndexMap("🙂xالعربية123e\u{301}")
        let extractor = CoreTextFonts.makeRegistry().makeExtractor()
        for unit in [TextIndexUnit.utf8, .utf16, .unicodeScalar] {
            let span = try source.convert(source.range(2..<source.text.utf16.count, in: .utf16), to: unit)
            let snapshot = try extractor.shape(span, request: request())
            let mapping = try XCTUnwrap(snapshot.mapping)
            XCTAssertEqual(mapping.coverage, span)
            XCTAssertEqual(Set(snapshot.runs.map(\.font)), snapshot.fonts.fonts)
            let starts = mapping.clusters.map { $0.source.bounds.lowerBound }
            XCTAssertNotEqual(starts, starts.sorted())
            for range in try source.graphemes(overlapping: span) {
                XCTAssertFalse(try mapping.clusters(overlapping: range).isEmpty)
            }
            XCTAssertFalse(mapping.carets.isEmpty)
            for caret in mapping.carets {
                XCTAssertEqual(try source.caret(at: caret.point, affinity: caret.affinity), caret.point)
            }
        }
        let empty = try source.range(2..<2, in: .utf16)
        XCTAssertEqual(try extractor.shape(empty, request: request()).mapping?.coverage, empty)
    }

    func testNativeLineOffset() throws {
        let source = TextIndexMap("🙂ABC rest")
        let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        let string = NSAttributedString(string: source.text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        let line = CTTypesetterCreateLine(CTTypesetterCreateWithAttributedString(string), CFRange(location: 2, length: 3))
        let transform = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 17, ty: 31)
        let extractor = CoreTextFonts.makeRegistry().makeExtractor()
        let snapshot = try extractor.extract(line, lineToUser: transform, source: source, unit: .utf8)
        let mapping = try XCTUnwrap(snapshot.mapping)
        XCTAssertEqual(mapping.coverage.bounds, 4..<7)
        XCTAssertEqual(mapping.clusters.map(\.source.bounds), [4..<5, 5..<6, 6..<7])
        XCTAssertEqual(mapping.carets.first?.position, Point2D(x: 17, y: 31))
        XCTAssertEqual(snapshot.runs.first?.runToUser.tx, 17)
        XCTAssertEqual(snapshot.runs.first?.runToUser.ty, 31)
        XCTAssertThrowsError(try extractor.extract(line, lineToUser: transform, source: TextIndexMap("x"), unit: .utf16))
    }

    func testVerticalAndLigatures() throws {
        let extractor = CoreTextFonts.makeRegistry().makeExtractor()
        let vertical = try extractor.shape(whole("文字"), request: request(orientation: .verticalLeftToRight))
        XCTAssertEqual(vertical.runs.first?.orientation, .verticalLeftToRight)
        let input = try whole("office")
        let plain = try extractor.shape(input, request: request(features: ["liga": 0]))
        XCTAssertEqual(plain.runs.flatMap(\.glyphs).count, 6)
    }
}

extension FontsTests {
    // Both synthetic faces use the same names and glyph index. Only the
    // triangle outline and horizontal advance of U+0041 differ.
    private func triangle(_ width: Int) throws -> [UInt8] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Triangle\(width)", withExtension: "ttf",
                                                  subdirectory: "Fixtures"))
        return try Array(Data(contentsOf: url))
    }

    func testPrivateFontRevisionAndLease() throws {
        let style = try request(["GC Test Triangle"])
        let external = CoreTextFonts.makeRegistry()
        func load() throws -> (TextSnapshot, any FontSnapshot, FontID, FontID) {
            let registry = CoreTextFonts.makeRegistry()
            let narrow = try registry.register(bytes: triangle(400), faceIndex: 0)
            let wide = try registry.register(bytes: triangle(800), faceIndex: 0)
            XCTAssertNotEqual(narrow, wide)
            XCTAssertThrowsError(try external.resolve(style))
            let snapshot = try registry.makeExtractor().shape(whole("A"), request: style)
            XCTAssertEqual(snapshot.runs.first?.font, try registry.resolve(style).id)
            return (snapshot, try registry.freeze([narrow, wide]), narrow, wide)
        }
        let (snapshot, lease, narrow, wide) = try load()
        let run = try XCTUnwrap(snapshot.runs.first)
        let glyph = try XCTUnwrap(run.glyphs.first)
        XCTAssertEqual(glyph.advance.x, 9.6, accuracy: 0.01)
        func width(_ outline: [PathElement2D]?) throws -> Double {
            try PathMeasure(XCTUnwrap(outline), tolerance: 0.001).bounds.size.width
        }
        XCTAssertEqual(try width(lease.outline(glyph.id, in: narrow)), 0.4, accuracy: 0.001)
        XCTAssertEqual(try width(lease.outline(glyph.id, in: wide)), 0.8, accuracy: 0.001)
        XCTAssertEqual(try width(snapshot.fonts.outline(glyph.id, in: run.font)), 0.4, accuracy: 0.001)
    }

    func testConcurrentRegistrationAndOutline() throws {
        let registry = CoreTextFonts.makeRegistry()
        let bytes = try triangle(400)
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            do {
                let id = try registry.register(bytes: bytes, faceIndex: 0)
                let lease = try registry.freeze([id])
                XCTAssertEqual(try registry.register(bytes: bytes, faceIndex: 0), id)
                XCTAssertFalse(try XCTUnwrap(lease.outline(GraphicsCore.GlyphID(1), in: id)).isEmpty)
            } catch { XCTFail("Concurrent access: \(error)") }
        }
    }

    func testOrderedCascade() throws {
        let registry = CoreTextFonts.makeRegistry()
        _ = try registry.register(bytes: triangle(400), faceIndex: 0)
        let style = try request(["GC Test Triangle", "Courier"])
        let snapshot = try registry.makeExtractor().shape(whole("AB"), request: style)
        XCTAssertEqual(snapshot.runs.count, 2)
        let fallback = try XCTUnwrap(snapshot.runs.last)
        let actual = try XCTUnwrap(fallback.glyphs.last)
        let expected = try registry.makeExtractor().shape(whole("B"), request: request(["Courier"]))
        XCTAssertEqual(actual.advance.x, try XCTUnwrap(expected.runs.first?.glyphs.first).advance.x, accuracy: 0.01)
    }
}

extension FontsTests {
    func testStyleAndMatrixIdentity() throws {
        let registry = CoreTextFonts.makeRegistry()
        let normal = try registry.resolve(request())
        func styled(_ style: FontStyle) throws -> FontFace {
            try registry.resolve(FontRequest(descriptor: request().descriptor, size: 24, style: style,
                                             language: "en", script: "Latn", features: FontFeatures([:]),
                                             orientation: .horizontal))
        }
        XCTAssertNotEqual(try styled(.italic).id, normal.id)
        XCTAssertNotEqual(try styled(.oblique(degrees: 12)).id, normal.id)
        XCTAssertNotEqual(try styled(.oblique(degrees: 12)).id, try styled(.oblique(degrees: -12)).id)
        XCTAssertThrowsError(try styled(.oblique(degrees: 90)))
        XCTAssertEqual(try styled(.normal).id, normal.id)
    }

    func testFallbackBoundariesBeforeShaping() throws {
        let registry = CoreTextFonts.makeRegistry()
        let source = TextIndexMap("👨‍👩‍👧‍👦")
        let missing = try request(["UnknownGraphicsCoreFace"])
        for bounds in [0..<1, 1..<7] {
            let partial = try source.range(bounds, in: .unicodeScalar)
            XCTAssertThrowsError(try registry.match(partial, request: missing)) {
                XCTAssertEqual($0 as? TextIndexError, .splitGrapheme)
            }
        }
        XCTAssertTrue(try registry.match(source.range(0..<0, in: .utf8), request: missing).isEmpty)
        let mixed = try whole("🙂office العربية 123👨‍👩‍👧‍👦")
        for unit in [TextIndexUnit.utf8, .utf16, .unicodeScalar] {
            let input = try mixed.source.convert(mixed, to: unit)
            let matches = try registry.match(input, request: request())
            var offset = input.bounds.lowerBound
            for match in matches {
                XCTAssertEqual(match.range.unit, unit)
                XCTAssertEqual(match.range.bounds.lowerBound, offset)
                offset = match.range.bounds.upperBound
            }
            XCTAssertEqual(offset, input.bounds.upperBound)
        }
    }

    func testPartialGraphemeAndTrailingControls() throws {
        let registry = CoreTextFonts.makeRegistry()
        let text = TextIndexMap("e\u{301}")
        let partial = try text.range(0..<1, in: .unicodeScalar)
        XCTAssertThrowsError(try registry.match(partial, request: request())) {
            XCTAssertEqual($0 as? TextIndexError, .splitGrapheme)
        }
        let hidden = try whole("A\u{200B}B")
        let matches = try registry.match(hidden, request: request())
        XCTAssertEqual(matches.first?.range.bounds.lowerBound, 0)
        XCTAssertEqual(matches.last?.range.bounds.upperBound, 5)
        let line = try registry.makeExtractor().shape(hidden, request: request())
        XCTAssertEqual(line.mapping?.clusters.map(\.source.bounds), [0..<1, 4..<5])
        XCTAssertEqual(line.runs.flatMap(\.glyphs).count, 2)
        let leading = try registry.makeExtractor().shape(whole("\u{200B}AB"), request: request())
        XCTAssertEqual(leading.mapping?.clusters.map(\.source.bounds), [3..<4, 4..<5])
        XCTAssertEqual(leading.mapping?.clusters.map(\.glyphRange), [0..<1, 1..<2])
        for value in ["\u{200B}", "A\n", "لا", "a\u{301}\u{323}", "A🇨🇳B"] {
            let input = try whole(value)
            let snapshot = try registry.makeExtractor().shape(input, request: request())
            XCTAssertEqual(snapshot.mapping?.coverage, input, value)
        }
    }
}
