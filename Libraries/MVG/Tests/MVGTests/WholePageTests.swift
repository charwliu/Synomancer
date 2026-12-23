import enum GraphicsCore.FillRule
import enum GraphicsCore.PathElement2D
import struct GraphicsCore.Point2D
import CoreGraphics
import Metal
import XCTest
@testable import MVG

private let font = FontID(value: UUID())
let photo = ImageID(value: UUID())
private let page = CGRect(x: 0, y: 0, width: 64, height: 64)
private let pixels = PixelRect(x: 0, y: 0, width: 64, height: 64)

struct Resources: MVGResourceSnapshot {
    let scopeID: UUID
    let references: MVGResourceUse
    let color: CGFloat

    init(scopeID: UUID = UUID(), references: MVGResourceUse = .init(), color: CGFloat = 1) {
        self.scopeID = scopeID
        self.references = references
        self.color = color
    }

    func image(_ id: ImageID) throws -> CGImage {
        guard id == photo else { throw MVGError.invalidResource }
        let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: color, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        return context.makeImage()!
    }
    func mask(_ id: MaskID) throws -> DisplayList { throw MVGError.invalidResource }
    func outline(font: FontID, glyph: UInt32) throws -> [PathElement2D]? {
        switch glyph {
        case 1: return CGRect(x: 0, y: -1, width: 0.5, height: 1).mvgPath
        case 2: return []
        default: return nil
        }
    }
    func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap? {
        guard glyph == 3 else { return nil }
        return GlyphBitmap(image: photo, boundsInEm: CGRect(x: 0, y: -1, width: 1, height: 1), isColor: true)
    }
}

private final class Source: MVGResourceFreezing {
    let scopeID = UUID()
    func freeze(_ use: MVGResourceUse) throws -> any MVGResourceSnapshot {
        guard use == MVGResourceUse(images: [photo], fonts: [font]) else { throw MVGError.invalidResource }
        return Resources(scopeID: scopeID, references: use)
    }
    func image(_ id: ImageID) throws -> CGImage { fatalError("live image access") }
    func mask(_ id: MaskID) throws -> DisplayList { fatalError("live mask access") }
    func outline(font: FontID, glyph: UInt32) throws -> [PathElement2D]? { fatalError("live font access") }
    func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap? { fatalError("live bitmap access") }
}

private func options(_ matrix: Matrix64 = .identity, aa: Antialiasing = .area) -> RenderOptions {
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
    func testSharedPathPreservesPrecisionAndFillRule() throws {
        let origin = 1_000_000_000.0
        let p = Point2D(x: origin + 0.125, y: origin + 0.25)
        let q = Point2D(x: origin + 0.5, y: origin + 0.75)
        let r = Point2D(x: origin + 0.875, y: origin + 0.125)
        let path: [PathElement2D] = [.move(p), .quad(q, r), .cubic(r, q, p), .close]
        let rule: FillRule = .evenOdd
        let recorder = try MVGRecorder(bounds: page, resources: Resources())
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
        let recorder = try MVGRecorder(bounds: page, resources: Resources())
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
        let recorder = try MVGRecorder(bounds: page, resources: Resources())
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
                let recorder = try MVGRecorder(bounds: page.offsetBy(dx: x, dy: x), resources: Resources())
                let rect = CGRect(x: x + 4 + delta, y: x + 6 + delta, width: 20, height: 18)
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
        let r = try MVGRecorder(bounds: page, resources: Resources())
        try r.save()
        try r.clip(CGRect(x: 0, y: 0, width: 20, height: 64).mvgPath, rule: .nonZero)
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
        try r.fill(CGRect(x: 40, y: 0, width: 8, height: 64).mvgPath, paint: .solid(.white), rule: .nonZero)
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
            let recorder = try MVGRecorder(bounds: page, resources: source)
            try recorder.drawImage(photo, in: CGRect(x: 4, y: 32, width: 12, height: 10))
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
        let recorder = try MVGRecorder(bounds: page, resources: Source())
        try recorder.drawImage(photo, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        // The source requires both resources. A failed finish must keep the image command.
        XCTAssertThrowsError(try recorder.finish())
        try recorder.drawGlyphs(glyphRun([2], [.zero]), paint: .solid(.white))
        let first = try recorder.finish()
        let other = try MVGRecorder(bounds: page, resources: Resources(color: 0))
        try other.drawImage(photo, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        let second = try other.finish()
        let parent = try MVGRecorder(bounds: page, resources: Resources())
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
        let body = try MVGRecorder(bounds: page, resources: Resources())
        for i in 0..<72 {
            let point = Point2D(Double(i % 9) * 6, Double(i / 9) * 6 - 10)
            try body.drawGlyphs(glyphRun([1], [point]), paint: .solid(.black))
        }
        let text = try body.finish()
        let renderer = try MVGRenderer()
        for x in [0, 32] {
            let highlight = try MVGRecorder(bounds: page, resources: Resources())
            try highlight.fill(CGRect(x: x, y: 0, width: 30, height: 64).mvgPath,
                               paint: .solid(.white), rule: .nonZero)
            let root = try MVGRecorder(bounds: page, resources: Resources())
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
        let list = try MVGRecorder(bounds: page, resources: Resources()).finish()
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
        let bad = try MVGRecorder(bounds: page, resources: Resources())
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
        let style = Stroke64(width: 2, join: .miter, startCap: .butt, endCap: .butt,
                             miterLimit: 4, dash: [], phase: 0)
        var reference: [UInt32]?
        for x in [0.0, 8388608, -8388608] {
            let recorder = try MVGRecorder(bounds: page.offsetBy(dx: x, dy: 0), resources: Resources())
            let gradient = Gradient([.init(0, .black), .init(1, .white)])
            try recorder.fill(CGRect(x: x, y: 0, width: 64, height: 16).mvgPath,
                              paint: .linear(gradient, from: .init(x, 0), to: .init(x + 64, 0)), rule: .nonZero)
            try recorder.setStrokeOpacity(0.5)
            try recorder.stroke([.move(.init(x + 4.25, 32)),
                                 .quad(.init(x + 16, 32), .init(x + 28, 32)),
                                 .cubic(.init(x + 32, 32), .init(x + 40, 36), .init(x + 48, 44))],
                                paint: .solid(.white), style: style)
            try recorder.concat(.init(translationX: x + 8, y: 48))
            try recorder.concat(.init(scaleX: 2, y: 1))
            try recorder.fill(CGRect(x: 0, y: 0, width: 8, height: 8).mvgPath,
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
