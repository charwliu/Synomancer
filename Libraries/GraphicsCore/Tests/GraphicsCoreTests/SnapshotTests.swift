import CoreGraphics
import GraphicsCore
import XCTest

private final class Faces: FontSnapshot {
    let fonts: Set<FontID>
    init(_ fonts: Set<FontID>) { self.fonts = fonts }
    func face(_ id: FontID) throws -> FontFace {
        guard fonts.contains(id) else { throw FontError.invalidResource }
        return try FontFace(id: id, metrics: FontMetrics(unitsPerEm: 1000, ascent: 0.8, descent: 0.2,
                                                       leading: 0, capHeight: nil, xHeight: nil))
    }
    func outline(_ glyph: GraphicsCore.GlyphID, in font: FontID) throws -> [PathElement2D]? {
        _ = try face(font)
        return []
    }
    func bitmap(_ glyph: GraphicsCore.GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        throw FontError.unsupported
    }
}

final class SnapshotTests: XCTestCase {
    private let scope = SIMD2<UInt64>(1, 2)
    private let origin = Point2D(x: 0, y: 0)
    private let identity = Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)

    func testImagesAndBudget() throws {
        let id = try ImageID(scope: scope, key: "tile", revision: 1)
        let profile = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData()) as Data
        func image(_ orientation: ImageOrientation, width: Int = 1, height: Int = 2) throws -> GraphicsCore.ImageResource {
            try GraphicsCore.ImageResource(id: id, width: width, height: height, rowBytes: 6, format: .rgba8,
                              space: .icc(profile: Array(profile)), orientation: orientation, bytes: Array(0..<12))
        }
        let tile = try image(.up)
        let budget = 12 + profile.count
        let snapshot = try ResourceSnapshot(scope: scope, images: [tile, tile], fonts: nil, maxImageBytes: budget)
        XCTAssertEqual(snapshot.imageBytes, budget)
        XCTAssertEqual(try snapshot.image(id).bytes, tile.bytes)
        XCTAssertThrowsError(try snapshot.image(ImageID(scope: scope, key: "tile", revision: 2))) {
            XCTAssertEqual($0 as? ResourceError, .stale)
        }
        XCTAssertThrowsError(try snapshot.image(ImageID(scope: scope, key: "absent", revision: 1))) {
            XCTAssertEqual($0 as? ResourceError, .missing)
        }
        XCTAssertThrowsError(try ResourceSnapshot(scope: scope, images: [tile], fonts: nil, maxImageBytes: budget - 1))
        XCTAssertThrowsError(try ResourceSnapshot(scope: scope, images: [tile, image(.down)], fonts: nil, maxImageBytes: budget))
        XCTAssertThrowsError(try ResourceSnapshot(scope: .zero, images: [tile], fonts: nil, maxImageBytes: budget))
        XCTAssertThrowsError(try image(.up, width: .max))
        XCTAssertThrowsError(try image(.up, height: .max))
        XCTAssertThrowsError(try image(.up, height: 1))
    }

    func testRequestsAndGlyphLimits() throws {
        let face = try FontDescriptor(families: ["Book"], variations: ["wght": 510])
        XCTAssertThrowsError(try FontDescriptor(families: ["Book"], variations: ["字": 1]))
        XCTAssertThrowsError(try FontDescriptor(families: ["Book"], weight: 1001))
        XCTAssertThrowsError(try FontFeatures(["invalid": 1]))
        let features = try FontFeatures(["liga": 1])
        XCTAssertThrowsError(try FontRequest(descriptor: face, size: 12, style: .oblique(degrees: .nan),
                                             language: nil, script: "Latn", features: features, orientation: .horizontal))
        let box = Rect2D(origin: origin, size: Size2D(width: 1, height: 1))
        XCTAssertNoThrow(try GlyphImage(format: .alpha8, width: 1, height: 1, bytes: [255], emBounds: box))
        XCTAssertThrowsError(try GlyphImage(format: .premultipliedSRGBA8, width: 1, height: 1, bytes: [255], emBounds: box))
        XCTAssertThrowsError(try GlyphImage(format: .alpha8, width: .max, height: .max, bytes: [], emBounds: box))
    }

    private func run(_ id: FontID, size: Double = 12) throws -> GlyphRun {
        let glyph = PositionedGlyph(id: GraphicsCore.GlyphID(1), position: origin, advance: Point2D(x: 10, y: 0))
        return try GlyphRun(font: id, fontSize: size, glyphs: [glyph, glyph],
                            orientation: .horizontal, runToUser: identity)
    }

    func testFontLeases() throws {
        let id = FontID(scope: scope, instance: .zero)
        let runs = try [run(id)]
        XCTAssertThrowsError(try run(id, size: .nan))
        XCTAssertThrowsError(try TextSnapshot(drawingOnly: runs, fonts: Faces([])))
        XCTAssertThrowsError(try ResourceSnapshot(scope: .zero, images: [], fonts: Faces([id]), maxImageBytes: 0))
        let foreign = FontID(scope: .zero, instance: id.instance)
        XCTAssertThrowsError(try TextSnapshot(drawingOnly: runs, fonts: Faces([foreign]))) {
            XCTAssertEqual($0 as? FontError, .wrongScope)
        }
        var faces: Faces? = Faces([id])
        let lease = { [weak faces] in faces }
        var snapshot: TextSnapshot? = try TextSnapshot(drawingOnly: runs, fonts: XCTUnwrap(faces))
        faces = nil
        XCTAssertNil(snapshot?.mapping)
        XCTAssertEqual(try snapshot?.fonts.face(id).id, id)
        XCTAssertNotNil(lease())
        snapshot = nil
        XCTAssertNil(lease())
    }

    func testLigatureFallbackAndVisualOrder() throws {
        let text = TextIndexMap("_ffiب1e\u{301}")
        func span(_ bounds: Range<Int>) throws -> GraphicsCore.TextRange {
            try text.range(bounds, in: .unicodeScalar)
        }
        let a = FontID(scope: scope, instance: .zero), b = FontID(scope: scope, instance: SIMD2(3, 4))
        let runs = try [run(a), run(b), run(a)]
        let clusters = try [
            GlyphCluster(source: span(4..<5), runIndex: 1, glyphRange: 0..<1),
            GlyphCluster(source: span(1..<4), runIndex: 0, glyphRange: 0..<1),
            GlyphCluster(source: span(5..<6), runIndex: 0, glyphRange: 1..<2),
            GlyphCluster(source: span(6..<8), runIndex: 1, glyphRange: 1..<2),
            GlyphCluster(source: span(6..<8), runIndex: 2, glyphRange: 0..<1),
            GlyphCluster(source: span(8..<8), runIndex: 2, glyphRange: 1..<2)
        ]
        let carets = try [TextCaret(point: span(4..<4), affinity: .upstream, position: origin),
                          TextCaret(point: span(4..<4), affinity: .downstream, position: Point2D(x: 10, y: 0))]
        let mapping = try TextMapping(runs: runs, coverage: span(1..<8), clusters: clusters, carets: carets)
        let snapshot = try TextSnapshot(mapping: mapping, fonts: Faces([a, b]))
        XCTAssertEqual(snapshot.mapping?.carets.count, 2)
        XCTAssertEqual(try mapping.clusters(overlapping: text.range(2..<10, in: .utf8)).map(\.runIndex), [0, 0, 1, 1, 2])
        XCTAssertEqual(try mapping.sources(runIndex: 0, glyphIndex: 0).map(\.bounds), [1..<4])
        XCTAssertEqual(try mapping.sources(runIndex: 2, glyphIndex: 1).map(\.bounds), [8..<8])
        XCTAssertThrowsError(try mapping.clusters(overlapping: span(0..<1)))
        XCTAssertThrowsError(try mapping.sources(runIndex: -1, glyphIndex: 0))
        let split = try TextCaret(point: span(7..<7), affinity: .upstream, position: origin)
        XCTAssertThrowsError(try TextMapping(runs: runs, coverage: span(1..<8), clusters: [], carets: [split])) {
            XCTAssertEqual($0 as? TextIndexError, .splitGrapheme)
        }
        XCTAssertThrowsError(try TextHit(caret: split, sources: [], inside: true))
        XCTAssertThrowsError(try TextSelectionGeometry(range: span(1..<4), contours: [[origin, origin]]))
        XCTAssertThrowsError(try TextMapping(runs: [], coverage: span(1..<8), clusters: clusters, carets: []))
    }
}
