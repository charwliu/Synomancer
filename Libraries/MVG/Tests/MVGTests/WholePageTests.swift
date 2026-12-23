import struct GraphicsCore.ResourceSnapshot
import struct GraphicsCore.ImageResource
import struct GraphicsCore.FontID
import protocol GraphicsCore.FontSnapshot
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

func testResources(red: UInt8 = 255) throws -> ResourceSnapshot {
    try ResourceSnapshot(scope: photo.scope, images: [testImage(photo, red: red)],
                         fonts: TestFonts(red: red), maxImageBytes: 16)
}

private struct TestFonts: FontSnapshot {
    let red: UInt8
    let fonts = Set([font])

    func face(_ id: FontID) throws -> FontFace {
        guard fonts.contains(id) else { throw MVGError.invalidResource }
        return try FontFace(id: id, metrics: .init(unitsPerEm: 1000, ascent: 1, descent: 0, leading: 0,
                                                  capHeight: nil, xHeight: nil))
    }

    func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]? {
        switch glyph.value {
        case 1: return Rect2D(x: 0, y: -1, width: 0.5, height: 1).mvgPath
        case 2: return []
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
    func snapshot() throws -> ResourceSnapshot { try testResources() }
}

private func options(_ matrix: Affine2D = .identity, aa: Antialiasing = .area) -> RenderOptions {
    RenderOptions(canvas: pixels, pageToPixels: matrix, region: pixels, antialiasing: aa)
}

func glyphRun(_ glyphs: [UInt32], _ positions: [Point2D]) -> GlyphRun {
    GlyphRun(id: UUID(), font: font, fontSize: 10, glyphs: glyphs, positions: positions,
             advances: Array(repeating: Point2D(100, 0), count: glyphs.count), orientation: .verticalRightToLeft,
             glyphTransforms: nil, runToUser: .init(translationX: 2, y: 20), drawingMode: .fill)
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
    func testSnapshotRejectsStaleMissingAndForeignReferencesEvenUnderEmptyClip() throws {
        let stale = try ImageID(scope: photo.scope, key: photo.key, revision: 2)
        let foreign = try ImageID(scope: .init(7, 8), key: photo.key, revision: photo.revision)
        let missing = try ImageID(scope: photo.scope, key: "absent", revision: 0)
        for (id, expected) in [(stale, MVGError.staleResource), (foreign, .invalidResource),
                               (missing, .invalidResource)] {
            let r = try MVGRecorder(bounds: page, resources: testResources())
            try r.clip([], rule: .evenOdd)
            try r.draw(path: page.mvgPath, paint: Paint(fill: .image(id, toUser: .identity)))
            XCTAssertThrowsError(try r.finish()) { XCTAssertEqual($0 as? MVGError, expected) }
            XCTAssertNoThrow(try r.save())
            try r.restore()
        }
    }

    @MainActor
    func testSnapshotPinsRevisionsAndOmitsUnusedResources() async throws {
        let newID = try ImageID(scope: photo.scope, key: photo.key, revision: 1)
        let old = try testImage(photo, red: 255)
        let new = try testImage(newID, red: 0)
        let snapshot = try ResourceSnapshot(scope: photo.scope, images: [old, old, new],
            fonts: TestFonts(red: 0), maxImageBytes: 32)
        XCTAssertEqual(snapshot.imageBytes, 32)
        let renderer = try MVGRenderer()
        for image in [new, old, new] {
            let r = try MVGRecorder(bounds: page, resources: snapshot)
            try r.drawImage(image.id, in: page)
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
        let run = glyphRun([4], [.zero])
        let empty = try ResourceSnapshot(scope: .zero, images: [], fonts: nil, maxImageBytes: 0)
        let bad = try MVGRecorder(bounds: page, resources: empty)
        try bad.drawGlyphs(run, brush: .solid(.init(1, 0, 0)))
        XCTAssertThrowsError(try bad.finish()) { XCTAssertEqual($0 as? MVGError, .invalidResource) }
        let r = try MVGRecorder(bounds: page, resources: testResources())
        try r.drawGlyphs(run, brush: .solid(.init(1, 0, 0)))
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
        let gradient = try Brush.gradient(.linear(start: .zero, end: .init(1, 0)), stops: [
            .init(offset: 0, color: .init(.init(0, 0, 0, 1), in: .sRGB)),
            .init(offset: 1, color: .init(.init(1, 1, 1, 1), in: .sRGB))
        ], interpolation: .sRGB, spread: .pad, toUser: .init(scaleX: 2, y: 2))
        func run(_ id: FontID) throws -> GlyphRun {
            try GlyphRun(id: UUID(), font: id, fontSize: 10, glyphs: [1], positions: [.zero],
                         advances: [.zero], orientation: .horizontal, glyphTransforms: nil,
                         runToUser: .identity, drawingMode: .stroke(.init(width: 1)))
        }
        let unleased = FontID(scope: font.scope, instance: .init(3, 4))
        XCTAssertThrowsError(try recorder.drawGlyphs(run(unleased), brush: gradient)) {
            XCTAssertEqual($0 as? MVGError, .invalidResource)
        }
        XCTAssertEqual(recorder.transform, .identity)
        try recorder.drawGlyphs(run(font), brush: gradient)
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
        let unsupported = try Brush.color(.init(.init(0, 1, 0, 1), in: .displayP3))
        XCTAssertThrowsError(try recorder.draw(path: page.mvgPath,
            paint: Paint(fill: pattern, stroke: unsupported, style: style))) {
            XCTAssertEqual($0 as? MVGError, .unsupportedFeature)
        }
        XCTAssertEqual(recorder.transform, .identity)
        let shrinking = try Brush.gradient(
            .radial(center: .zero, radius: 1, focus: .zero, focalRadius: 2),
            stops: [.init(offset: 0, color: .init(.init(0, 0, 0, 1), in: .sRGB)),
                    .init(offset: 1, color: .init(.init(1, 1, 1, 1), in: .sRGB))],
            interpolation: .sRGB, spread: .pad, toUser: .identity)
        XCTAssertThrowsError(try recorder.draw(path: page.mvgPath,
            paint: Paint(fill: pattern, stroke: shrinking, style: style))) {
            XCTAssertEqual($0 as? MVGError, .unsupportedFeature)
        }
        let red = try Brush.solid(.init(1, 0, 0))
        try recorder.draw(path: page.mvgPath, paint: Paint(fill: red, rule: .evenOdd, stroke: red, style: style))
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
        let gradient = try Brush.gradient(.linear(start: .zero, end: .init(1, 0)), stops: [
            .init(offset: 0, color: .init(.init(0, 0, 0, 1), in: .sRGB)),
            .init(offset: 1, color: .init(.init(1, 1, 1, 1), in: .sRGB))
        ], interpolation: .sRGB, spread: .pad,
           toUser: .init(a: 32, b: 0, c: 0, d: 1, tx: 8, ty: 0))
        let tile = try Brush.pattern(.init(tile: photo, step: .init(width: 8, height: 4), toUser: .identity))
        let path = Rect2D(x: 8, y: 8, width: 32, height: 32).mvgPath
        try recorder.draw(path: path, paint: Paint(fill: gradient, stroke: tile, style: .init(width: 4)))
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
        XCTAssertThrowsError(try recorder.drawGlyphs(glyphRun([1], []), paint: .solid(.white)))
        XCTAssertThrowsError(try recorder.beginLayer(.init(isolated: false)))
        try recorder.save()
        try recorder.beginLayer(.init())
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
        try recorder.drawImage(photo, in: page)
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
        try r.beginLayer(.init(opacity: 0.5))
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
            let recorder = try MVGRecorder(bounds: page, resources: source.snapshot())
            try recorder.drawImage(photo, in: Rect2D(x: 4, y: 32, width: 12, height: 10))
            try recorder.drawGlyphs(glyphRun([1, 2, 1, 3], [.zero, .zero, .init(10, 0), .init(20, 0)]),
                                    paint: .solid(.white))
            list = try recorder.finish()
        }
        XCTAssertNil(released)
        let renderer = try MVGRenderer()
        for aa in Antialiasing.allCases {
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
        try recorder.drawImage(photo, in: Rect2D(x: 0, y: 0, width: 16, height: 16))
        try recorder.save()
        XCTAssertThrowsError(try recorder.finish())
        try recorder.restore()
        try recorder.drawGlyphs(glyphRun([2], [.zero]), paint: .solid(.white))
        let first = try recorder.finish()
        let otherID = try ImageID(scope: .init(8, 9), key: photo.key, revision: photo.revision)
        let snapshot = try ResourceSnapshot(scope: otherID.scope, images: [testImage(otherID, red: 0)],
                                            fonts: nil, maxImageBytes: 16)
        let other = try MVGRecorder(bounds: page, resources: snapshot)
        try other.drawImage(otherID, in: Rect2D(x: 0, y: 0, width: 16, height: 16))
        let second = try other.finish()
        let parent = try MVGRecorder(bounds: page, resources: testResources())
        try parent.draw(first, transform: .identity, opacity: 1)
        try parent.draw(second, transform: .init(translationX: 20, y: 0), opacity: 1)
        try parent.draw(first, transform: .init(translationX: 40, y: 0), opacity: 0.5)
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
            try body.drawGlyphs(glyphRun([1], [point]), paint: .solid(.black))
        }
        let text = try body.finish()
        let renderer = try MVGRenderer()
        for x in [0, 32] {
            let highlight = try MVGRecorder(bounds: page, resources: testResources())
            try highlight.fill(Rect2D(x: Double(x), y: 0, width: 30, height: 64).mvgPath,
                               paint: .solid(.white), rule: .nonZero)
            let root = try MVGRecorder(bounds: page, resources: testResources())
            try root.draw(highlight.finish(), transform: .identity, opacity: 1)
            try root.draw(text, transform: .identity, opacity: 1)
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
        try bad.drawGlyphs(glyphRun([42], [.zero]), paint: .solid(.black))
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
