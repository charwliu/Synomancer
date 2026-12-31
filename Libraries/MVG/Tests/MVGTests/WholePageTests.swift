import class GraphicsCore.TextIndexMap
import struct GraphicsCore.TextMapping
import struct GraphicsCore.GlyphRun
import struct GraphicsCore.TextBlob
import struct GraphicsCore.ResourceTable
import struct GraphicsCore.ImageResource
import struct GraphicsCore.FontID
import protocol GraphicsCore.FontResources
import struct GraphicsCore.FontFace
import struct GraphicsCore.GlyphID
import struct GraphicsCore.GlyphImage
import struct GraphicsCore.Paint
import enum GraphicsCore.Brush
import enum GraphicsCore.Geometry64
import struct GraphicsCore.ImageID
import struct GraphicsCore.StrokeStyle
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.FillRule
import enum GraphicsCore.PathElement2D
import struct GraphicsCore.Point2D
import CoreGraphics
import Metal
import XCTest
@testable import MVG

private let font = FontID(scope: .zero, instance: .init(1, 2))
let photo = try! ImageID(scope: .zero, key: UUID().uuidString, revision: 0)
private let page = Rect2D(x: 0, y: 0, width: 64, height: 64)
private let pixels = PixelRect(x: 0, y: 0, width: 64, height: 64)

func testImage(_ id: ImageID, red: UInt8) throws -> ImageResource {
    try ImageResource(id: id, width: 2, height: 2, rowBytes: 8, format: .premultipliedRGBA8,
                      space: .sRGB, orientation: .up,
                      bytes: Array(repeating: [red, 0, 0, 255], count: 4).flatMap { $0 })
}

func testResources(red: UInt8 = 255) throws -> ResourceTable {
    try ResourceTable(scope: photo.scope, images: [testImage(photo, red: red)],
                         fonts: TestFonts(red: red), maxImageBytes: 16)
}

private final class LeaseProbe: Sendable {}

private struct TestFonts: FontResources {
    var probe: LeaseProbe? = nil
    let red: UInt8
    var fonts: Set<FontID> = [font]

    func face(_ id: FontID) throws -> FontFace {
        guard fonts.contains(id) else { throw MVGError.invalidResource }
        return try FontFace(id: id, metrics: .init(unitsPerEm: 1000, ascent: 1, descent: 0, leading: 0,
                                                  capHeight: nil, xHeight: nil))
    }

    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]? {
        switch glyph.value {
        case 1: return Rect2D(x: 0, y: -1, width: 0.5, height: 1).mvgPath
        case 2: return []
        case 99: throw MVGError.missingGlyph
        default: return nil
        }
    }

    func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        if glyph.value == 4 {
            return try GlyphImage(format: .alpha8, width: 1, height: 1, bytes: [128],
                                  emBounds: Rect2D(x: 0, y: -1, width: 1, height: 1))
        }
        guard glyph.value == 3 else { throw MVGError.missingGlyph }
        return try GlyphImage(format: .premultipliedSRGBA8, width: 1, height: 1, bytes: [red, 0, 0, 255],
                              emBounds: Rect2D(x: 0, y: -1, width: 1, height: 1))
    }
}

private final class Source {
    func resourceTable() throws -> ResourceTable { try testResources() }
}

private func options(_ matrix: Affine2D = .identity, aa: CoverageSampling = .area) -> RenderOptions {
    RenderOptions(canvas: pixels, pageToPixels: matrix, region: pixels, antialiasing: aa)
}

func testText(_ glyphs: [UInt32], _ positions: [Point2D], red: UInt8 = 255) throws -> TextBlob {
    guard glyphs.count == positions.count else { throw MVGError.invalidGeometry }
    let run = try GlyphRun(font: font, fontSize: 10, glyphs: zip(glyphs, positions).map {
        .init(id: .init($0), position: $1, advance: .init(100, 0))
    }, orientation: .verticalRightToLeft, runToUser: .init(translationX: 2, y: 20))
    return try TextBlob(drawingOnly: [run], fonts: TestFonts(red: red))
}

private func bytes(_ output: PageOutput) -> [UInt32] {
    var data = [UInt32](repeating: 0, count: 64 * 64)
    data.withUnsafeMutableBytes {
        output.texture.getBytes($0.baseAddress!, bytesPerRow: 256,
                                from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
    }
    return data
}

final class WholePageTests: XCTestCase {
    func testResourceTableRejectsStaleMissingAndForeignReferencesEvenUnderEmptyClip() throws {
        let stale = try ImageID(scope: photo.scope, key: photo.key, revision: 2)
        let foreign = try ImageID(scope: .init(7, 8), key: photo.key, revision: photo.revision)
        let missing = try ImageID(scope: photo.scope, key: "absent", revision: 0)
        for (id, expected) in [(stale, MVGError.staleResource), (foreign, .invalidResource),
                               (missing, .invalidResource)] {
            let r = try MVGRecorder(bounds: page, resources: testResources())
            try r.clip([], rule: .evenOdd)
            try r.draw(path: page.mvgPath, paint: GraphicsCore.Paint(fill: .image(id, toUser: .identity)))
            XCTAssertThrowsError(try r.finish()) { XCTAssertEqual($0 as? MVGError, expected) }
            XCTAssertNoThrow(try r.save())
            try r.restore()
        }
    }

    @MainActor
    func testResourceTablePinsRevisionsAndOmitsUnusedResources() async throws {
        let newID = try ImageID(scope: photo.scope, key: photo.key, revision: 1)
        let old = try testImage(photo, red: 255)
        let new = try testImage(newID, red: 0)
        let table = try ResourceTable(scope: photo.scope, images: [old, old, new],
            fonts: TestFonts(red: 0), maxImageBytes: 32)
        XCTAssertEqual(table.imageBytes, 32)
        let renderer = try MVGRenderer()
        for image in [new, old, new] {
            let r = try MVGRecorder(bounds: page, resources: table)
            try r.draw(image: image.id, in: page)
            let list = try r.finish()
            XCTAssertEqual(list.resources.scope, photo.scope)
            XCTAssertEqual(list.resources.imageBytes, 16)
            XCTAssertEqual(Set(list.resources.images.keys), [image.id])
            XCTAssertNil(list.resources.fonts)
            let output = try await renderer.renderOutput(list, options: options())
            XCTAssertEqual(bytes(output)[32 * 64 + 32] & 255, UInt32(image.bytes[0]))
        }
    }

    @MainActor
    func testGlyphLeaseRequiredAndAlphaBitmapTinted() async throws {
        let run = try testText([4], [.zero])
        let empty = try ResourceTable(scope: .zero, images: [], fonts: nil, maxImageBytes: 0)
        let bad = try MVGRecorder(bounds: page, resources: empty)
        XCTAssertThrowsError(try bad.draw(text: run, paint: .init(fill: .solid(.init(1, 0, 0))))) { XCTAssertEqual($0 as? MVGError, .invalidResource) }
        let r = try MVGRecorder(bounds: page, resources: testResources())
        try r.draw(text: run, paint: .init(fill: .solid(.init(1, 0, 0))))
        let list = try r.finish()
        XCTAssertTrue(list.resources.images.isEmpty)
        XCTAssertEqual(list.resources.fonts?.fonts, [font])
        for mode in [TextRasterization.automatic, .glyphAtlas] {
            let result = try await MVGRenderer().renderOutput(list, options: .init(
                canvas: pixels, pageToPixels: .identity, region: pixels, textRasterization: mode))
            let pixel = bytes(result)[15 * 64 + 7]
            XCTAssertEqual(pixel >> 24, 128, accuracy: 1)
            XCTAssertEqual(pixel & 255, 128, accuracy: 1)
            XCTAssertEqual(pixel & 0x00ffff00, 0)
        }
    }

    func testTransformedGlyphStrokeChecksLeaseBeforeExpansion() throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        let gradient = try Brush.gradient(.init(geometry: .linear(start: .zero, end: .init(1, 0)), stops: [
            .init(offset: 0, color: .init(.init(0, 0, 0, 1), in: .sRGB)),
            .init(offset: 1, color: .init(.init(1, 1, 1, 1), in: .sRGB))
        ], interpolation: .sRGB, spread: .pad, toUser: .init(scaleX: 2, y: 2)))
        let stroke = try GraphicsCore.Paint(fill: nil, stroke: gradient, style: .init(width: 1))
        let unleased = FontID(scope: font.scope, instance: .init(3, 4))
        let other = try GlyphRun(font: unleased, fontSize: 10,
            glyphs: [.init(id: .init(1), position: .zero, advance: .zero)],
            orientation: .horizontal, runToUser: .identity)
        let text = try TextBlob(drawingOnly: [other], fonts: TestFonts(red: 0, fonts: [unleased]))
        XCTAssertThrowsError(try recorder.draw(text: text, paint: stroke)) {
            XCTAssertEqual($0 as? MVGError, .invalidResource)
        }
        XCTAssertEqual(recorder.transform, .identity)
        try recorder.draw(text: testText([1], [.zero]), paint: stroke)
        let list = try recorder.finish()
        XCTAssertEqual(list.commandCount, 1)
        XCTAssertNil(list.resources.fonts)
    }

    func testSharedTransformOrderAndInvalidGeometry() throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        let outer = Affine2D(translationX: 1_000_000_000.125, y: -7)
        let inner = Affine2D(a: -2, b: 0, c: 1, d: 3, tx: 1, ty: 4)
        try recorder.concat(outer)
        try recorder.concat(inner)
        let t = recorder.transform
        XCTAssertEqual(t, try Geometry64.compose(outer, inner))
        XCTAssertEqual(t.mapPoint(.init(3, 2)), .init(999_999_997.125, 3))
        XCTAssertEqual(try t.inverted().mapPoint(t.mapPoint(.init(3, 2))).x, 3, accuracy: 1e-6)
        let rect = Rect2D(x: 1, y: 2, width: 3, height: 4)
        XCTAssertEqual(rect.applying(inner), Rect2D(x: -5, y: 10, width: 10, height: 12))
        XCTAssertThrowsError(try recorder.concat(.init(scaleX: 0, y: 1)))
        XCTAssertEqual(recorder.transform, t)
        XCTAssertThrowsError(try MVGRecorder(bounds: .null, resources: testResources()))
        XCTAssertThrowsError(try MVGRecorder(bounds: .init(x: 0, y: 0, width: -1, height: 1),
                                             resources: testResources()))
        // A finite inverse exists even when the unscaled determinant overflows.
        let huge = Affine2D(scaleX: 1e200, y: 1e200)
        XCTAssertEqual(try huge.checked().inverted().a, 1e-200)
    }

    func testSharedPaintRollbackAndDashNormalization() throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        let style = try StrokeStyle(width: 2, dash: [3, 1, 2], phase: -1)
        XCTAssertEqual(style.dash, [3, 1, 2, 3, 1, 2])
        XCTAssertEqual(style.phase, 11)
        let pattern = try Brush.pattern(.init(tile: photo, step: .init(width: 6, height: 4), toUser: .identity))
        let unsupported = try Brush.color(.init(.init(0, Double.greatestFiniteMagnitude, 0, 1), in: .sRGB))
        XCTAssertThrowsError(try recorder.draw(path: page.mvgPath,
            paint: GraphicsCore.Paint(fill: pattern, stroke: unsupported, style: style))) {
            XCTAssertEqual($0 as? MVGError, .unsupportedFeature)
        }
        XCTAssertEqual(recorder.transform, .identity)
        let red = try Brush.solid(.init(1, 0, 0))
        try recorder.draw(path: page.mvgPath, paint: GraphicsCore.Paint(fill: red, rule: .evenOdd, stroke: red, style: style))
        let list = try recorder.finish()
        XCTAssertEqual(list.commandCount, 2)
        let storage = try XCTUnwrap(list.storage as? Recording)
        XCTAssertTrue(storage.images.isEmpty)
        guard case .shape(_, _, .evenOdd, nil, _) = storage.commands.first,
              case .shape(let outline, _, .nonZero, nil, _) = storage.commands.last
        else { return XCTFail("Expected fill before expanded dash outline") }
        XCTAssertFalse(outline.path.isEmpty)
    }

    func testSharedGradientAndImageStrokePixels() async throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        let gradient = try Brush.gradient(.init(geometry: .linear(start: .zero, end: .init(1, 0)), stops: [
            .init(offset: 0, color: .init(.init(0, 0, 0, 1), in: .sRGB)),
            .init(offset: 1, color: .init(.init(1, 1, 1, 1), in: .sRGB))
        ], interpolation: .sRGB, spread: .pad,
           toUser: .init(a: 32, b: 0, c: 0, d: 1, tx: 8, ty: 0)))
        let tile = try Brush.pattern(.init(tile: photo, step: .init(width: 8, height: 4), toUser: .identity))
        let path = Rect2D(x: 8, y: 8, width: 32, height: 32).mvgPath
        try recorder.draw(path: path, paint: GraphicsCore.Paint(fill: gradient, stroke: tile, style: .init(width: 4)))
        XCTAssertEqual(recorder.transform, .identity)
        let list = try recorder.finish()
        let storage = try XCTUnwrap(list.storage as? Recording)
        guard case .shape(_, .image(let id, let matrix, .repeatPattern), _, nil, _) = storage.commands.last
        else { return XCTFail("Pattern stroke must be expanded and resolved") }
        XCTAssertEqual(id, photo)
        XCTAssertEqual(matrix, Affine2D(scaleX: 4, y: 2))
        let renderer = try MVGRenderer()
        let result = bytes(try await renderer.renderOutput(list, options: options()))
        XCTAssertEqual(result[20 * 64 + 8], 0xff0000ff)
        XCTAssertLessThan(result[20 * 64 + 12] & 255, 50)
        XCTAssertGreaterThan(result[20 * 64 + 36] & 255, 200)
        XCTAssertEqual(result[20 * 64 + 48], 0)
    }

    func testSharedPathPreservesPrecisionAndFillRule() throws {
        let origin = 1_000_000_000.0
        let p = Point2D(x: origin + 0.125, y: origin + 0.25)
        let q = Point2D(x: origin + 0.5, y: origin + 0.75)
        let r = Point2D(x: origin + 0.875, y: origin + 0.125)
        let path: [PathElement2D] = [.move(p), .quad(q, r), .cubic(r, q, p), .close]
        let rule: FillRule = .evenOdd
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        try recorder.concat(.init(translationX: -origin, y: -origin))
        try recorder.clip(path, rule: rule)
        try recorder.fill(path, paint: .solid(.black), rule: rule)
        let list = try recorder.finish()
        let recording = try XCTUnwrap(list.storage as? Recording)
        guard case .clip(let clip, _, let clipRule, _, _) = recording.commands.first,
              case .shape(let shape, _, let fillRule, _, _) = recording.commands.dropFirst().first
        else { return XCTFail("Expected a clip followed by a fill") }
        XCTAssertEqual(clipRule, rule)
        XCTAssertEqual(fillRule, rule)
        XCTAssertEqual(clip.path, path)
        XCTAssertEqual(shape.path, path)
        XCTAssertEqual(shape.bounds.width, 0.75)
        XCTAssertEqual(shape.bounds.height, 0.625)

        let unchanged = path.transformed(by: .identity)
        path.withUnsafeBufferPointer { original in
            unchanged.withUnsafeBufferPointer { XCTAssertEqual($0.baseAddress, original.baseAddress) }
        }
        let local = path.transformed(by: .init(translationX: -origin, y: -origin))
        XCTAssertEqual(local, [.move(.init(x: 0.125, y: 0.25)),
                               .quad(.init(x: 0.5, y: 0.75), .init(x: 0.875, y: 0.125)),
                               .cubic(.init(x: 0.875, y: 0.125), .init(x: 0.5, y: 0.75),
                                      .init(x: 0.125, y: 0.25)), .close])
    }

    func testAtomicValidationAndSealing() throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        XCTAssertThrowsError(try recorder.restore())
        XCTAssertThrowsError(try recorder.setBlend(.clip))
        XCTAssertThrowsError(try recorder.setFillOpacity(.nan))
        XCTAssertThrowsError(try recorder.concat(.init(scaleX: 0, y: 1)))
        XCTAssertEqual(recorder.transform, .identity)
        XCTAssertThrowsError(try recorder.fill([.move(.init(.infinity, 0))], paint: .solid(.black), rule: .nonZero))
        let collapsed = try GlyphRun(font: font, fontSize: 10, glyphs: [
            .init(id: .init(1), position: .zero, advance: .zero)
        ], orientation: .horizontal, runToUser: .init(scaleX: 0, y: 1))
        let invalid = try TextBlob(drawingOnly: [collapsed], fonts: TestFonts(red: 255))
        XCTAssertThrowsError(try recorder.draw(text: invalid, paint: .init(fill: .solid(.init(0, 0, 0)))))
        XCTAssertThrowsError(try recorder.beginLayer(.init(bounds: page, opacity: 1, isolated: false)))
        try recorder.save()
        try recorder.beginLayer(.init(bounds: page, opacity: 1))
        XCTAssertThrowsError(try recorder.restore())
        XCTAssertThrowsError(try recorder.finish())
        try recorder.endLayer()
        try recorder.restore()
        let list = try recorder.finish()
        XCTAssertEqual(list.commandCount, 2)
        XCTAssertThrowsError(try recorder.save())
        XCTAssertThrowsError(try recorder.finish())
    }

    @MainActor
    func testCancelledImageFreezeKeepsRecordingWritable() async throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        try recorder.draw(image: photo, in: page)
        try await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertThrowsError(try recorder.finish()) { XCTAssertTrue($0 is CancellationError) }
        }.value
        XCTAssertEqual(try recorder.finish().commandCount, 1)
    }

    @MainActor
    func testPrecisionAndConcurrentCompilation() async throws {
        let renderer = try MVGRenderer()
        for delta in [0.25, 0.5, 0.75] {
            var baseline: [UInt32]?
            for x in [0.0, 8388608, -8388608] {
                let recorder = try MVGRecorder(bounds: page.offsetBy(dx: x, dy: x), resources: testResources())
                let rect = Rect2D(x: x + 4 + delta, y: x + 6 + delta, width: 20, height: 18)
                try recorder.fill(rect.mvgPath, paint: .solid(.white), rule: .nonZero)
                let list = try recorder.finish()
                async let first = renderer.compile(list)
                async let second = renderer.compile(list)
                let pair = try await (first, second)
                XCTAssertTrue((pair.0.storage as? PagePlan) === (pair.1.storage as? PagePlan))
                let frame = try await renderer.renderOutput(list, options: options(.init(translationX: -x, y: -x)))
                let result = bytes(frame)
                XCTAssertEqual(result[10 * 64 + 10], 0xffffffff)
                XCTAssertEqual(Double(result[10 * 64 + 4] >> 24), (1 - delta) * 255, accuracy: 1)
                if let baseline { XCTAssertTrue(result == baseline) } else { baseline = result }
            }
        }
        let count = await renderer.compilationCount
        XCTAssertEqual(count, 9)
    }

    @MainActor
    func testClipStateAndGroupOpacity() async throws {
        let r = try MVGRecorder(bounds: page, resources: testResources())
        try r.save()
        try r.clip(Rect2D(x: 0, y: 0, width: 20, height: 64).mvgPath, rule: .nonZero)
        try r.concat(.init(translationX: 10, y: 0))
        try r.setFillOpacity(0.5)
        try r.beginLayer(.init(bounds: page, opacity: 0.5))
        for _ in 0..<2 { try r.fill(page.mvgPath, paint: .solid(.white), rule: .nonZero) }
        try r.endLayer()
        try r.restore()
        try r.save()
        try r.clip([], rule: .evenOdd)
        try r.fill(page.mvgPath, paint: .solid(.white), rule: .nonZero)
        try r.restore()
        try r.fill(Rect2D(x: 40, y: 0, width: 8, height: 64).mvgPath, paint: .solid(.white), rule: .nonZero)
        let frame = try await MVGRenderer().renderOutput(r.finish(), options: options())
        let data = bytes(frame)
        XCTAssertEqual(data[2], 0)
        XCTAssertEqual(data[15] >> 24, 64, accuracy: 1)
        XCTAssertEqual(data[25], 0)
        XCTAssertEqual(data[44], 0xffffffff)
    }

    @MainActor
    func testFrozenGlyphsAndImages() async throws {
        weak let released: Source?
        let list: DisplayList
        do {
            let source = Source()
            released = source
            let recorder = try MVGRecorder(bounds: page, resources: source.resourceTable())
            try recorder.draw(image: photo, in: Rect2D(x: 4, y: 32, width: 12, height: 10))
            try recorder.draw(text: testText([1, 2, 1, 3], [.zero, .zero, .init(10, 0), .init(20, 0)]), paint: .init(fill: .solid(.init(1, 1, 1))))
            list = try recorder.finish()
        }
        XCTAssertNil(released)
        let renderer = try MVGRenderer()
        for aa in CoverageSampling.allCases {
            let result = bytes(try await renderer.renderOutput(list, options: options(aa: aa)))
            XCTAssertEqual(result[15 * 64 + 4], 0xffffffff)
            XCTAssertEqual(result[15 * 64 + 9], 0)
            XCTAssertEqual(result[15 * 64 + 14], 0xffffffff)
            XCTAssertEqual(result[15 * 64 + 25], 0xff0000ff)
            XCTAssertEqual(result[36 * 64 + 8], 0xff0000ff)
        }
    }
}

extension WholePageTests {
    @MainActor
    func testAtomicFreezeRetryAndIndependentDomains() async throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        try recorder.draw(image: photo, in: Rect2D(x: 0, y: 0, width: 16, height: 16))
        try recorder.save()
        XCTAssertThrowsError(try recorder.finish())
        try recorder.restore()
        try recorder.draw(text: testText([2], [.zero]), paint: .init(fill: .solid(.init(1, 1, 1))))
        let first = try recorder.finish()
        let otherID = try ImageID(scope: .init(8, 9), key: photo.key, revision: photo.revision)
        let table = try ResourceTable(scope: otherID.scope, images: [testImage(otherID, red: 0)],
                                            fonts: nil, maxImageBytes: 16)
        let other = try MVGRecorder(bounds: page, resources: table)
        try other.draw(image: otherID, in: Rect2D(x: 0, y: 0, width: 16, height: 16))
        let second = try other.finish()
        let parent = try MVGRecorder(bounds: page, resources: testResources())
        try parent.draw(list: first, transform: .identity, opacity: 1)
        try parent.draw(list: second, transform: .init(translationX: 20, y: 0), opacity: 1)
        try parent.draw(list: first, transform: .init(translationX: 40, y: 0), opacity: 0.5)
        let renderer = try MVGRenderer()
        let result = bytes(try await renderer.renderOutput(parent.finish(), options: options()))
        XCTAssertEqual(result[8], 0xff0000ff)
        XCTAssertEqual(result[28], 0xff000000)
        XCTAssertEqual(result[48] >> 24, 128, accuracy: 1)
        let count = await renderer.compilationCount
        XCTAssertEqual(count, 3)
    }

    @MainActor
    func testStaticReuseAcrossOverlayReplacement() async throws {
        let body = try MVGRecorder(bounds: page, resources: testResources())
        for i in 0..<72 {
            let point = Point2D(Double(i % 9) * 6, Double(i / 9) * 6 - 10)
            try body.draw(text: testText([1], [point]), paint: .init(fill: .solid(.init(0, 0, 0))))
        }
        let text = try body.finish()
        let renderer = try MVGRenderer()
        for x in [0, 32] {
            let highlight = try MVGRecorder(bounds: page, resources: testResources())
            try highlight.fill(Rect2D(x: Double(x), y: 0, width: 30, height: 64).mvgPath,
                               paint: .solid(.white), rule: .nonZero)
            let root = try MVGRecorder(bounds: page, resources: testResources())
            try root.draw(list: highlight.finish(), transform: .identity, opacity: 1)
            try root.draw(list: text, transform: .identity, opacity: 1)
            let result = bytes(try await renderer.renderOutput(root.finish(), options: options(aa: .msaa16)))
            XCTAssertEqual(result[4 * 64 + 4], 0xff000000)
            XCTAssertEqual(result[60 * 64 + x + 4], 0xffffffff)
            XCTAssertEqual(result[60 * 64 + 36 - x], 0)
        }
        let count = await renderer.compilationCount
        XCTAssertEqual(count, 5)
    }

    @MainActor
    func testWholePageBindingAndRejections() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let list = try MVGRecorder(bounds: page, resources: testResources()).finish()
        let tile = try await renderer.render(list, options: options())
        XCTAssertEqual(tile.region, pixels)
        XCTAssertEqual(tile.sample, pixels)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                                                                 width: 64, height: 64, mipmapped: false)
        descriptor.usage = .renderTarget
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
        try tile.bindFragmentTexture(to: encoder, index: 0)
        XCTAssertThrowsError(try tile.bindFragmentTexture(to: encoder, index: -1))
        encoder.endEncoding()
        let completed = await withCheckedContinuation { continuation in
            command.addCompletedHandler { buffer in continuation.resume(returning: buffer.status == .completed) }
            command.commit()
        }
        XCTAssertTrue(completed)
        do {
            _ = try await renderer.render(list, options: .init(canvas: pixels, pageToPixels: .identity,
                                                               region: .init(x: 60, y: 1, width: 8, height: 8)))
            XCTFail("Out-of-bounds request was accepted")
        } catch MVGError.invalidTarget {}
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await renderer.render(list, options: options())
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled render was published")
        } catch is CancellationError {}
        let bad = try MVGRecorder(bounds: page, resources: testResources())
        try bad.draw(text: testText([42], [.zero]), paint: .init(fill: .solid(.init(0, 0, 0))))
        do {
            _ = try await renderer.render(bad.finish(), options: options())
            XCTFail("Missing glyph was silently dropped")
        } catch MVGError.missingGlyph {}
    }
}

extension WholePageTests {
    @MainActor
    func testCurveStrokeGradientAndMixedCoverage() async throws {
        let renderer = try MVGRenderer()
        let style = try StrokeStyle(width: 2, join: .miter, startCap: .butt, endCap: .butt,
                             miterLimit: 4, dash: [], phase: 0)
        var reference: [UInt32]?
        for x in [0.0, 8388608, -8388608] {
            let recorder = try MVGRecorder(bounds: page.offsetBy(dx: x, dy: 0), resources: testResources())
            let gradient = Gradient([.init(0, .black), .init(1, .white)])
            try recorder.fill(Rect2D(x: x, y: 0, width: 64, height: 16).mvgPath,
                              paint: .linear(gradient, from: .init(x, 0), to: .init(x + 64, 0)), rule: .nonZero)
            try recorder.setStrokeOpacity(0.5)
            try recorder.stroke([.move(.init(x + 4.25, 32)),
                                 .quad(.init(x + 16, 32), .init(x + 28, 32)),
                                 .cubic(.init(x + 32, 32), .init(x + 40, 36), .init(x + 48, 44))],
                                paint: .solid(.white), style: style)
            try recorder.concat(.init(translationX: x + 8, y: 48))
            try recorder.concat(.init(scaleX: 2, y: 1))
            try recorder.fill(Rect2D(x: 0, y: 0, width: 8, height: 8).mvgPath,
                              paint: .image(photo, imageToUser: .init(scaleX: 4, y: 4), extend: .pad),
                              rule: .nonZero)
            let frame = try await renderer.renderOutput(recorder.finish(),
                                                        options: options(.init(translationX: -x, y: 0)))
            let data = bytes(frame)
            XCTAssertLessThan(data[8 * 64 + 2] & 255, data[8 * 64 + 61] & 255)
            XCTAssertEqual(data[32 * 64 + 10] >> 24, 128, accuracy: 1)
            XCTAssertEqual(data[50 * 64 + 12], 0xff0000ff)
            XCTAssertEqual(data[50 * 64 + 26], 0)
            if let reference { XCTAssertTrue(data == reference) } else { reference = data }
        }
    }
}

extension WholePageTests {
    @MainActor
    func testMappedTextUsesAbsoluteGlyphPositionsAndTransforms() async throws {
        let source = TextIndexMap("ffie\u{301}")
        let span = try source.range(0..<5, in: .unicodeScalar)
        let run = try GlyphRun(font: font, fontSize: 10, glyphs: [
            .init(id: .init(1), position: .init(30, 0), advance: .init(1000, 0)),
            .init(id: .init(1), position: .zero, advance: .zero, transform: .init(translationX: 8, y: 0))
        ], orientation: .verticalLeftToRight, runToUser: .init(translationX: 2, y: 20))
        let mapping = try TextMapping(runs: [run], coverage: span, clusters: [
            .init(source: source.range(0..<3, in: .unicodeScalar), runIndex: 0, glyphRange: 0..<1),
            .init(source: source.range(3..<5, in: .unicodeScalar), runIndex: 0, glyphRange: 1..<2)
        ], carets: [])
        let lease = TestFonts(red: 255)
        let mapped = try TextBlob(mapping: mapping, fonts: lease)
        let drawing = try TextBlob(drawingOnly: [run], fonts: lease)
        let renderer = try MVGRenderer()
        var results = [[UInt32]]()
        for blob in [mapped, drawing] {
            let recorder = try MVGRecorder(bounds: page, resources: testResources())
            let context: any MVGContext = recorder
            try context.concat(.init(translationX: 4, y: 0))
            try context.draw(text: blob, paint: .init(fill: .solid(.init(1, 1, 1))))
            let output = try await renderer.renderOutput(recorder.finish(), options: options())
            let data = bytes(output)
            XCTAssertEqual(data[15 * 64 + 37], 0xffffffff)
            XCTAssertEqual(data[15 * 64 + 15], 0xffffffff)
            XCTAssertEqual(data[15 * 64 + 7], 0)
            results.append(data)
        }
        XCTAssertTrue(results[0] == results[1])
    }

    func testTextPaintFailureRollsBackEveryRun() throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        let runs = try testText([1], [.zero]).runs + testText([99], [.zero]).runs
        let text = try TextBlob(drawingOnly: runs, fonts: TestFonts(red: 255))
        let gradient = try Brush.gradient(.init(geometry: .linear(start: .zero, end: .init(1, 0)), stops: [
            .init(offset: 0, color: .init(.init(0, 0, 0, 1), in: .sRGB)),
            .init(offset: 1, color: .init(.init(1, 1, 1, 1), in: .sRGB))
        ], interpolation: .sRGB, spread: .pad, toUser: .init(scaleX: 2, y: 2)))
        try recorder.concat(.init(translationX: 3, y: 1))
        let saved = recorder.transform
        let tile = try Brush.pattern(.init(tile: photo, step: .init(width: 8, height: 4), toUser: .identity))
        let paint = try GraphicsCore.Paint(fill: tile, stroke: gradient, style: .init(width: 1))
        XCTAssertThrowsError(try recorder.draw(text: text, paint: paint)) {
            XCTAssertEqual($0 as? MVGError, .missingGlyph)
        }
        XCTAssertEqual(recorder.transform, saved)
        try recorder.draw(path: page.mvgPath, paint: .init(fill: .solid(.init(0, 0, 0))))
        let list = try recorder.finish()
        XCTAssertEqual(list.commandCount, 1)
        XCTAssertNil(list.resources.fonts)
        XCTAssertTrue(list.resources.images.isEmpty)
    }

    @MainActor
    func testNestedImageMasksWithGroupOpacityAndTile() async throws {
        let r = try MVGRecorder(bounds: page, resources: testResources())
        let box = Rect2D(x: 0, y: 0, width: 32, height: 32)
        try r.concat(.init(translationX: 8, y: 8))
        try r.beginLayer(.init(bounds: box, opacity: 0.5, mask: .alpha(photo)))
        try r.beginLayer(.init(bounds: box, opacity: 1, mask: .luminance(photo)))
        for _ in 0..<2 { try r.draw(path: page.mvgPath, paint: .init(fill: .solid(.init(1, 1, 1)))) }
        try r.endLayer()
        try r.endLayer()
        let list = try r.finish()
        XCTAssertEqual(list.resources.images.count, 1)
        let renderer = try MVGRenderer()
        let full = bytes(try await renderer.renderOutput(list, options: options()))
        XCTAssertEqual(full[16 * 64 + 16] >> 24, 27, accuracy: 1)
        XCTAssertEqual(full[16 * 64 + 5], 0)
        XCTAssertEqual(full[16 * 64 + 45], 0)
        let region = PixelRect(x: 12, y: 12, width: 32, height: 32)
        let tile = try await renderer.renderOutput(list, options: .init(canvas: pixels,
            pageToPixels: .identity, region: region), indexed: true)
        var data = [UInt32](repeating: 0, count: 32 * 32)
        tile.texture.getBytes(&data, bytesPerRow: 128, from: MTLRegionMake2D(0, 0, 32, 32), mipmapLevel: 0)
        for y in 0..<32 {
            let start = (y + 12) * 64 + 12
            XCTAssertTrue(data[(y * 32)..<(y * 32 + 32)].elementsEqual(full[start..<(start + 32)]))
        }
    }

    func testAlphaMaskWithPaddedRows() async throws {
        let image = try ImageResource(id: photo, width: 2, height: 2, rowBytes: 3, format: .alpha8,
            space: .sRGB, orientation: .up, bytes: [128, 128, 0, 128, 128, 255])
        let resources = try ResourceTable(scope: photo.scope, images: [image], fonts: nil, maxImageBytes: 6)
        let recorder = try MVGRecorder(bounds: page, resources: resources)
        try recorder.beginLayer(.init(bounds: page, opacity: 1, mask: .alpha(photo)))
        try recorder.draw(path: page.mvgPath, paint: .init(fill: .solid(.init(1, 1, 1))))
        try recorder.endLayer()
        let output = try await MVGRenderer().renderOutput(recorder.finish(), options: options())
        let data = bytes(output)
        for y in [16, 48] {
            XCTAssertEqual(data[y * 64 + 16] >> 24, 128, accuracy: 1)
        }
    }

    func testLayerBlends() async throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        try recorder.draw(path: page.mvgPath, paint: .init(fill: .solid(.init(0, 0, 0))))
        let modes: [MVGBlend] = [.normal, .multiply, .screen, .overlay, .darken, .lighten]
        for (index, mode) in modes.enumerated() {
            let box = Rect2D(x: Double(index * 10), y: 0, width: 10, height: 64)
            try recorder.beginLayer(.init(bounds: box, opacity: 1, blend: mode))
            try recorder.draw(path: page.mvgPath, paint: .init(fill: .solid(.init(1, 1, 1))))
            try recorder.endLayer()
        }
        let output = try await MVGRenderer().renderOutput(recorder.finish(), options: options())
        let data = bytes(output)
        for (i, expected) in [255, 0, 255, 0, 0, 255].enumerated() {
            XCTAssertEqual(Int(data[32 * 64 + i * 10 + 5] & 255), expected, "mode \(modes[i])")
        }
    }

    func testMaskValidationAndLayerStack() throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        XCTAssertThrowsError(try MVGLayer(bounds: page, opacity: .nan))
        XCTAssertThrowsError(try MVGLayer(bounds: .zero, opacity: 1))
        XCTAssertThrowsError(try recorder.endLayer())
        let stale = try ImageID(scope: photo.scope, key: photo.key, revision: 1)
        try recorder.beginLayer(.init(bounds: page, opacity: 0, mask: .alpha(stale)))
        try recorder.save()
        XCTAssertThrowsError(try recorder.endLayer())
        try recorder.restore()
        try recorder.endLayer()
        XCTAssertThrowsError(try recorder.finish()) { XCTAssertEqual($0 as? MVGError, .staleResource) }
    }
}

extension WholePageTests {
    @MainActor
    private func checkGlyphTile(_ list: DisplayList) async throws -> [UInt32] {
        let renderer = try MVGRenderer()
        let full = bytes(try await renderer.renderOutput(list, options: options()))
        let region = PixelRect(x: 4, y: 12, width: 36, height: 7)
        let tile = try await renderer.renderOutput(list, options: .init(canvas: pixels,
            pageToPixels: .identity, region: region), indexed: true)
        var data = [UInt32](repeating: 0, count: 36 * 7)
        tile.texture.getBytes(&data, bytesPerRow: 144, from: MTLRegionMake2D(0, 0, 36, 7), mipmapLevel: 0)
        for y in 0..<7 {
            let start = (y + 12) * 64 + 4
            XCTAssertEqual(Array(data[(y * 36)..<(y * 36 + 36)]), Array(full[start..<(start + 36)]))
        }
        return full
    }

    @MainActor
    func testPatternGlyphPhaseAndBitmapCoverage() async throws {
        let image = try ImageResource(id: photo, width: 2, height: 1, rowBytes: 8,
            format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: [255,0,0,255, 0,0,255,255])
        let table = try ResourceTable(scope: photo.scope, images: [image], fonts: TestFonts(red: 255), maxImageBytes: 8)
        let recorder = try MVGRecorder(bounds: page, resources: table)
        let tile = try Brush.pattern(.init(tile: photo, step: .init(width: 8, height: 4),
                                           toUser: .init(translationX: 1, y: 0)))
        let text = try testText([1,1,4,3], [.zero, .init(8,0), .init(16,0), .init(32,0)])
        try recorder.draw(text: text, paint: .init(fill: tile))
        let data = try await checkGlyphTile(recorder.finish())
        let row = 15 * 64
        XCTAssertEqual(data[row+3], data[row+11])
        XCTAssertNotEqual(data[row+3], data[row+6])
        XCTAssertEqual(data[row+19] >> 24, 128, accuracy: 1)
        XCTAssertEqual(data[row+19] & 255, (data[row+3] & 255) / 2, accuracy: 1)
        XCTAssertEqual(data[row+39], 0xff0000ff)
    }

    @MainActor
    func testPatternStrokeAndTransformedBitmapStroke() async throws {
        let text = try testText([1,4,3], [.zero, .init(16,0), .init(32,0)])
        let tile = try Brush.pattern(.init(tile: photo, step: .init(width: 8, height: 4), toUser: .identity))
        let gradient = try Brush.gradient(.init(geometry: .linear(start: .zero, end: .init(1, 0)), stops: [
            .init(offset: 0, color: .init(.init(0, 0, 0, 1), in: .sRGB)),
            .init(offset: 1, color: .init(.init(1, 1, 1, 1), in: .sRGB))
        ], interpolation: .sRGB, spread: .pad, toUser: .init(scaleX: 48, y: 2)))
        for stroke in [tile, gradient] {
            let recorder = try MVGRecorder(bounds: page, resources: testResources())
            try recorder.draw(text: text, paint: .init(fill: gradient, stroke: stroke, style: .init(width: 4)))
            let data = try await checkGlyphTile(recorder.finish())
            let row = 15 * 64
            XCTAssertEqual(data[row+15], 0)
            XCTAssertEqual(data[row+16] >> 24, 255)
            XCTAssertEqual(data[row+23] >> 24, 128, accuracy: 1)
            XCTAssertEqual(data[row+23] & 255, 63, accuracy: 3)
            XCTAssertEqual(data[row+39], 0xff0000ff)
            XCTAssertEqual(data[row+45] >> 24, 255)
            XCTAssertEqual(data[row+46], 0)
            if case .pattern = stroke {
                XCTAssertEqual(data[row+18], 0xff0000ff)
                XCTAssertEqual(data[row+6], 0xff0000ff)
            }
        }
    }

    func testPatternLeaseLifetimeAndRunOrder() throws {
        weak var observed: LeaseProbe?
        var list: DisplayList?
        do {
            let probe = LeaseProbe()
            observed = probe
            let fonts = TestFonts(probe: probe, red: 255)
            let runs = try testText([1], [.zero]).runs + testText([4], [.zero]).runs
            let text = try TextBlob(drawingOnly: runs, fonts: fonts)
            let tile = try Brush.pattern(.init(tile: photo, step: .init(width: 8, height: 4), toUser: .identity))
            let recorder = try MVGRecorder(bounds: page, resources: testResources())
            try recorder.draw(text: text, paint: .init(fill: tile, stroke: tile, style: .init(width: 2)))
            list = try recorder.finish()
        }
        XCTAssertNotNil(observed)
        do {
            let storage = try XCTUnwrap(list?.storage as? Recording)
            XCTAssertEqual(storage.commands.compactMap { command -> Bool? in
                guard case .text(let run, _, _) = command else { return nil }
                return run.stroke != nil
            }, [false, false, true, true])
        }
        list = nil
        XCTAssertNil(observed)
    }

    func testBitmapContourHolesAndIslands() throws {
        let bitmap = try GlyphBitmap(.init(format: .alpha8, width: 4, height: 4,
            bytes: [128,128,128,0, 128,0,128,0, 128,128,128,0, 0,0,0,128],
            emBounds: .init(x: 0, y: 0, width: 4, height: 4)))
        let path = try bitmap.contour().cgPath
        XCTAssertTrue(path.contains(.init(x: 0.5, y: 0.5)))
        XCTAssertFalse(path.contains(.init(x: 1.5, y: 1.5)))
        XCTAssertTrue(path.contains(.init(x: 3.5, y: 3.5)))
    }

    @MainActor
    func testAsymmetricPatternCapsAcrossTile() async throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        let tile = try Brush.pattern(.init(tile: photo, step: .init(width: 8, height: 4), toUser: .identity))
        let style = try StrokeStyle(width: 8, startCap: .round, endCap: .square, dash: [8,12])
        let start = Point2D(10,16), end = Point2D(38,16)
        try recorder.draw(path: [.move(start), .cubic(start, end, end)],
                          paint: .init(fill: nil, stroke: tile, style: style))
        let data = try await checkGlyphTile(recorder.finish())
        for x in [10,30] {
            XCTAssertEqual(data[12*64+x-4], 0)
            XCTAssertEqual(data[15*64+x-3], 0xff0000ff)
            XCTAssertEqual(data[12*64+x+10], 0xff0000ff)
        }
    }
}

extension WholePageTests {
    @MainActor
    func testPointContoursAcrossTiles() async throws {
        let recorder = try MVGRecorder(bounds: page, resources: testResources())
        let p = Point2D(10, 16), q = Point2D(24, 16), r = Point2D(38, 16)
        let path: [PathElement2D] = [
            .move(p), .line(p), .line(p), .move(q), .quad(q, q),
            .move(r), .cubic(r, r, r), .close, .move(.init(54, 16))
        ]
        let style = try StrokeStyle(width: 8, startCap: .round, endCap: .square)
        try recorder.stroke(path, paint: .solid(.white), style: style)
        let data = try await checkGlyphTile(recorder.finish())
        for x in [10, 24, 38] {
            XCTAssertEqual(data[12*64+x-4], 0)
            XCTAssertEqual(data[15*64+x-3], 0xffffffff)
            XCTAssertEqual(data[12*64+x+3], 0xffffffff)
            XCTAssertEqual(data[15*64+x+4], 0)
        }
        XCTAssertEqual(data[16*64+54], 0)
    }

    func testExpandedPointCapsInPenSpace() throws {
        let p = Point2D(10, 16)
        let path = try RecordedPath([.move(p), .line(p), .move(.init(20, 16)), .line(.init(30, 16))])
        let square = try path.stroked(.init(width: 8, startCap: .square, endCap: .square)).cgPath
        XCTAssertTrue(square.contains(.init(x: 6.5, y: 12.5)))
        XCTAssertFalse(square.contains(.init(x: 5, y: 16)))
        XCTAssertTrue(square.contains(.init(x: 33, y: 13)))
        let mixed = try path.stroked(.init(width: 8, startCap: .round, endCap: .square)).cgPath
        XCTAssertFalse(mixed.contains(.init(x: 6.5, y: 12.5)))
        XCTAssertTrue(mixed.contains(.init(x: 7, y: 16)))
        XCTAssertTrue(mixed.contains(.init(x: 13.5, y: 12.5)))
    }
}

private extension RecordedPath {
    var cgPath: CGPath {
        let result = CGMutablePath()
        func point(_ p: Point2D) -> CGPoint { CGPoint(x: p.x, y: p.y) }
        for element in path {
            switch element {
            case .move(let p): result.move(to: point(p))
            case .line(let p): result.addLine(to: point(p))
            case .quad(let a, let b): result.addQuadCurve(to: point(b), control: point(a))
            case .cubic(let a, let b, let c): result.addCurve(to: point(c), control1: point(a), control2: point(b))
            case .close: result.closeSubpath()
            }
        }
        return result
    }
}
