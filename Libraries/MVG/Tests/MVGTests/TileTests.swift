import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.PathElement2D
import struct GraphicsCore.Point2D
import CoreGraphics
import Metal
import XCTest
@testable import MVG

private func read(_ output: PageOutput) -> [UInt8] {
    let texture = output.texture
    var data = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
    data.withUnsafeMutableBytes {
        texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    }
    return data
}

final class TileTests: XCTestCase {
    @MainActor
    func testOffscreenBitmapGlyphsDoNotConsumeTextureSlots() async throws {
        let renderer = try MVGRenderer()
        let bounds = Rect2D(x: 0, y: 0, width: 6400, height: 64)
        let root = try MVGRecorder(bounds: bounds, resources: testResources())
        // Every placement overlaps the tile, but only one bitmap does. Each
        // resource domain resolves the same ID to a distinct image.
        for i in 0..<80 {
            let child = try MVGRecorder(bounds: bounds, resources: testResources())
            try child.draw(text: testText([3], [.init(Double(i * 80), 0)]), paint: .init(fill: .solid(.init(0, 0, 0))))
            try root.draw(list: child.finish(), transform: .identity, opacity: 1)
        }
        let list = try root.finish()
        for mode in [TextRasterization.automatic, .nativeBitmap] {
            let options = RenderOptions(canvas: .init(x: 0, y: 0, width: 6400, height: 64),
                                        pageToPixels: .identity,
                                        region: .init(x: 4000, y: 0, width: 64, height: 64),
                                        textRasterization: mode)
            let pixels = read(try await renderer.renderOutput(list, options: options))
            XCTAssertEqual(pixels[(14 * 64 + 4) * 4], 255)
            XCTAssertEqual(pixels[(14 * 64 + 24) * 4 + 3], 0)
        }
    }

    @MainActor
    func testStitchedVersusWhole() async throws {
        let renderer = try MVGRenderer()
        let canvas = PixelRect(x: 0, y: 0, width: 125, height: 109)
        let bounds = Rect2D(x: -20, y: -20, width: 160, height: 150)
        let child = try MVGRecorder(bounds: bounds, resources: testResources())
        try child.save()
        try child.clip(Rect2D(x: 6, y: 4, width: 88, height: 77).mvgPath, rule: .nonZero)
        try child.beginLayer(.init(bounds: bounds, opacity: 0.7))
        let gradient = Gradient([.init(0, .black), .init(1, .white)])
        try child.fill(bounds.mvgPath, paint: .linear(gradient, from: .zero, to: .init(100, 80)), rule: .nonZero)
        let curve: [PathElement2D] = [.move(.init(0, 26)), .cubic(.init(30, 100), .init(60, -10), .init(100, 78))]
        try child.stroke(curve, paint: .solid(.white),
                         style: .init(width: 3, join: .miter, startCap: .square, endCap: .square,
                                      miterLimit: 4, dash: [], phase: 0))
        try child.draw(image: photo, in: Rect2D(x: 25, y: 38, width: 50, height: 12))
        try child.draw(text: testText([1, 1, 1], [.init(8, 0), .init(44, 6), .init(76, 2)]), paint: .init(fill: .solid(.init(1, 1, 1))))
        try child.endLayer()
        try child.restore()
        let root = try MVGRecorder(bounds: bounds, resources: testResources())
        try root.fill(bounds.mvgPath, paint: .solid(.black), rule: .nonZero)
        try root.draw(list: child.finish(), transform: .init(translationX: 1.5, y: 3), opacity: 0.8)
        let list = try root.finish()
        let matrix = Affine2D(translationX: 14.25, y: 0.5).rotated(by: 0.13).scaledBy(x: 1.17, y: 1.08)
        for aa in Antialiasing.allCases {
            let options = RenderOptions(canvas: canvas, pageToPixels: matrix, region: canvas,
                                        background: .white, antialiasing: aa)
            let whole = read(try await renderer.renderOutput(list, options: options, indexed: false))
            let indexed = read(try await renderer.renderOutput(list, options: options, indexed: true))
            XCTAssertTrue(whole == indexed)
            XCTAssertTrue(whole.contains { $0 > 0 && $0 < 255 })
            for bleed in [0, 2] {
                var stitched = [UInt8](repeating: 0, count: whole.count)
                for x in [0, 61] {
                    for y in [0, 53] {
                        let region = PixelRect(x: x, y: y, width: x == 0 ? 61 : 64, height: y == 0 ? 53 : 56)
                        let tile = RenderOptions(canvas: canvas, pageToPixels: matrix, region: region,
                                                 bleed: bleed, background: .white, antialiasing: aa)
                        let output = try await renderer.renderOutput(list, options: tile)
                        let data = read(output)
                        let sample = tile.sample
                        XCTAssertEqual(output.texture.width, sample.width)
                        XCTAssertEqual(output.texture.height, sample.height)
                        for row in y..<(y + region.height) {
                            let src = ((row - sample.y) * sample.width + x - sample.x) * 4
                            let dst = (row * canvas.width + x) * 4
                            stitched[dst..<(dst + region.width * 4)] = data[src..<(src + region.width * 4)]
                        }
                    }
                }
                let diff = zip(whole, stitched).map { abs(Int($0) - Int($1)) }
                let peak = diff.max()!
                let pixel = diff.firstIndex(of: peak)! / 4
                XCTAssertLessThanOrEqual(peak, 1, "\(aa) bleed \(bleed) at \(pixel % canvas.width),\(pixel / canvas.width)")
            }
        }
    }

    @MainActor
    func testSparseIndexAndReuse() async throws {
        let renderer = try MVGRenderer()
        let bounds = Rect2D(x: 0, y: 0, width: 32768, height: 256)
        let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
        try recorder.save()
        try recorder.clip(bounds.mvgPath, rule: .nonZero)
        try recorder.beginLayer(.init(bounds: bounds, opacity: 0.5))
        for i in 0..<2048 {
            try recorder.fill(Rect2D(x: Double(i * 16), y: 0, width: 8, height: 16).mvgPath,
                              paint: .solid(.white), rule: .nonZero)
        }
        try recorder.endLayer()
        try recorder.restore()
        let list = try recorder.finish()
        let compiled = try await renderer.compile(list)
        let plan = try XCTUnwrap(compiled.storage as? PagePlan)
        let selected = try plan.spatial.query(Rect2D(x: 128, y: 0, width: 10, height: 10), nativeBitmap: false)
        XCTAssertEqual(selected.commands, [0, 1, 10, 2050, 2051])
        XCTAssertLessThanOrEqual(selected.testedLeaves, 16)
        for i in 0..<100 {
            let scale = i % 2 + 1
            let canvas = PixelRect(x: 0, y: 0, width: 32768 * scale, height: 256 * scale)
            let region = PixelRect(x: 16 * i * scale, y: 0, width: 16, height: 16)
            let options = RenderOptions(canvas: canvas, pageToPixels: .init(scaleX: CGFloat(scale), y: CGFloat(scale)),
                                        region: region, priority: i % 3 == 0 ? .visible : .prefetch)
            let data = read(try await renderer.renderOutput(list, options: options))
            XCTAssertEqual(data[3], 128, accuracy: 1)
        }
        let count = await renderer.compilationCount
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testClampedBleedAndOverflow() async throws {
        let renderer = try MVGRenderer()
        let canvas = PixelRect(x: 0, y: 0, width: 1000, height: 800)
        let region = PixelRect(x: 512, y: 512, width: 488, height: 288)
        let list = try MVGRecorder(bounds: .init(x: 0, y: 0, width: 1000, height: 800), resources: testResources()).finish()
        let output = try await renderer.render(list, options: .init(canvas: canvas, pageToPixels: .identity,
                                                                    region: region, bleed: 2))
        XCTAssertEqual(output.region, region)
        XCTAssertEqual(output.sample, .init(x: 510, y: 510, width: 490, height: 290))
        let full = RenderOptions(canvas: canvas, pageToPixels: .identity, region: region, bleed: .max)
        try full.validatePage()
        XCTAssertEqual(full.sample, canvas)
        let invalid = PixelRect(x: Int.max, y: 0, width: 2, height: 5)
        XCTAssertThrowsError(try RenderOptions(canvas: canvas, pageToPixels: .identity, region: invalid).validatePage())
    }
}

extension TileTests {
    @MainActor
    func testLargeCanvasLocalPrecisionAndWinding() async throws {
        let renderer = try MVGRenderer()
        let origin = 8_388_608
        let canvas = PixelRect(x: 0, y: 0, width: origin * 2, height: 64)
        let region = PixelRect(x: origin, y: 0, width: 64, height: 64)
        for fraction in [0.25, 0.5, 0.75] {
            var reference: [UInt8]?
            for offset in [0, origin, -origin] {
                let x = Double(offset)
                let bounds = Rect2D(x: Double(offset - origin), y: 0, width: Double(origin * 2), height: 64)
                let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
                try recorder.fill(bounds.mvgPath, paint: .solid(.white), rule: .nonZero)
                let edge = x + 8 + fraction
                try recorder.fill([.move(.init(edge, 8)), .line(.init(edge, 26)),
                                   .line(.init(x + 50, 26)), .line(.init(x + 50, 8))],
                                  paint: .solid(.black), rule: .nonZero)
                try recorder.fill([.move(.init(x - 8000000, 40)), .cubic(.init(x - 3000000, 28),
                                   .init(x + 3000000, 52), .init(x + 8000000, 40)),
                                   .line(.init(x + 8000000, 60)), .line(.init(x - 8000000, 60))],
                                  paint: .solid(.black), rule: .nonZero)
                let matrix = Affine2D(translationX: CGFloat(origin - offset), y: 0)
                let options = RenderOptions(canvas: canvas, pageToPixels: matrix, region: region)
                let pixels = read(try await renderer.renderOutput(recorder.finish(), options: options))
                XCTAssertEqual(Int(pixels[(12 * 64 + 8) * 4]), Int(255 * fraction), accuracy: 1)
                XCTAssertEqual(pixels[32 * 64 * 4], 255)
                XCTAssertEqual(pixels[46 * 64 * 4], 0)
                XCTAssertEqual(pixels[62 * 64 * 4], 255)
                if let reference { XCTAssertTrue(reference == pixels) } else { reference = pixels }
            }
        }
    }
}

extension TileTests {
    @MainActor
    func testNestedSelectionSkipsUnrelatedImageSlotsAndGlyphs() async throws {
        let renderer = try MVGRenderer()
        let bounds = Rect2D(x: 0, y: 0, width: 8192, height: 64)
        let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
        let childBounds = Rect2D(x: 0, y: 0, width: 64, height: 64)
        for i in 0..<80 {
            let child = try MVGRecorder(bounds: childBounds, resources: testResources())
            try child.draw(image: photo, in: childBounds)
            try recorder.draw(list: child.finish(), transform: .init(translationX: CGFloat(i * 80), y: 0), opacity: 1)
        }
        let positions = (0..<80).map { Point2D(Double($0 * 80), 0) }
        try recorder.draw(text: testText(Array(repeating: 1, count: 80), positions), paint: .init(fill: .solid(.init(0, 0, 0))))
        let list = try recorder.finish()
        let plan = try await renderer.compile(list)
        let index = try XCTUnwrap(plan.storage as? PagePlan).spatial
        let selected = try index.query(Rect2D(x: 4000, y: 0, width: 64, height: 64), nativeBitmap: false)
        XCTAssertEqual(selected.commands, [50, 80])
        XCTAssertEqual(selected.glyphs[80], [50])
        let tile = RenderOptions(canvas: .init(x: 0, y: 0, width: 8192, height: 64), pageToPixels: .identity,
                                 region: .init(x: 4000, y: 0, width: 64, height: 64))
        let pixels = read(try await renderer.renderOutput(list, options: tile))
        XCTAssertEqual(pixels[0], 255)
        XCTAssertEqual(pixels[(14 * 64 + 4) * 4], 0)
        XCTAssertEqual(pixels[(14 * 64 + 4) * 4 + 3], 255)
    }
}

extension TileTests {
    func testDenseMedianSelectionMatchesLinearOrder() async throws {
        let renderer = try MVGRenderer()
        let bounds = Rect2D(x: 0, y: 0, width: 512, height: 512)
        let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
        var boxes = [Rect2D]()
        for i in 0..<4096 {
            // Repeated centers, ordered runs and interleaved off-page paths.
            let x = i % 3 == 0 ? 120 : i % 600
            let box = Rect2D(x: Double(x), y: Double((i / 17) % 100), width: 6, height: 5)
            boxes.append(box)
            try recorder.fill(box.mvgPath, paint: .solid(.white), rule: .nonZero)
        }
        let scene = try await renderer.compile(recorder.finish())
        for query in [bounds, Rect2D(x: 122, y: 35, width: 2, height: 20),
                      Rect2D(x: 362, y: 67, width: 74, height: 25)] {
            let expected = boxes.indices.filter { boxes[$0].intersects(query) }
            XCTAssertEqual(try scene.intersecting(query), expected)
        }
    }
}
