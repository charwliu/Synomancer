import struct GraphicsCore.GlyphRun
import struct GraphicsCore.TextBlob
import struct GraphicsCore.ResourceTable
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Point2D
import CoreText
import Foundation
import ImageIO
import Metal
import XCTest
@_spi(EBook) @testable import MVG

private let canvas = PixelRect(x: 0, y: 0, width: 384, height: 80)
private let bounds = Rect2D(x: 0, y: 0, width: 384, height: 80)
private let baseline = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 8, ty: 48)

private func request(_ mode: TextRasterization = .glyphAtlas) -> RenderOptions {
    RenderOptions(canvas: canvas, pageToPixels: .identity, region: canvas, textRasterization: mode)
}

private func text(_ string: String, size: CGFloat = 24) -> CTLine {
    let font = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, size, nil)
    return CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
        .init(kCTFontAttributeName as String): font, .init(kCTLigatureAttributeName as String): 1
    ]))
}

private func recordLine(_ line: CTLine, provider: CoreTextFontProvider, color: RGBA = .white,
                    transform: Affine2D = baseline) throws -> DisplayList {
    let result = try provider.makeLayoutAdapter().extract(line, lineToUser: transform)
    let recorder = try MVGRecorder(bounds: bounds, resources: provider.resources(for: result.shaped.runs))
    let runs = result.shaped.runs
    let blob = try TextBlob(drawingOnly: runs, fonts: provider.snapshot(for: Set(runs.map(\.font))))
    let rgba = SIMD4<Double>(color.value)
    try recorder.draw(text: blob, paint: .init(fill: .solid(.init(rgba.x, rgba.y, rgba.z, rgba.w))))
    return try recorder.finish()
}

private func pixels(_ texture: any MTLTexture) -> [UInt8] {
    var data = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
    data.withUnsafeMutableBytes {
        texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    }
    return data
}

private func reference(_ line: CTLine) throws -> [UInt8] {
    let context = try XCTUnwrap(CGContext(data: nil, width: 384, height: 80, bitsPerComponent: 8,
                                         bytesPerRow: 1536, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setShouldSmoothFonts(false)
    context.textPosition = CGPoint(x: 8, y: 32)
    CTLineDraw(line, context)
    return Array(UnsafeRawBufferPointer(start: context.data, count: 1536 * 80))
}

final class CoreTextTests: XCTestCase, @unchecked Sendable {
    func testAtlasOnlyFirstPageDefersVectorKernels() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        var pipelines = try Pipelines(device: device, glyphOnly: true)
        let atlas = try pipelines.atlasState(format: .bgra8Unorm)
        XCTAssertFalse(pipelines.hasVectorKernels)
        _ = try pipelines.state(for: "bbox_clear")
        XCTAssertTrue(pipelines.hasVectorKernels)
        XCTAssertTrue(try pipelines.atlasState(format: .bgra8Unorm) === atlas)
    }

    func testBookTextScissorAndFractionalFallback() async throws {
        let renderer = try MVGRenderer()
        let child = try recordLine(text("Ordinary paragraph"), provider: CoreTextFontProvider())
        let page = try RenderRequest.coreTextPage(pageToPixels: .identity,
            region: .init(x: 0, y: 0, width: 384, height: 80))
        func render(_ left: Double, opacity: Double = 1) async throws -> ([UInt8], Int) {
            let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
            try recorder.save()
            try recorder.clip(Rect2D(x: left, y: 0, width: 320, height: 80).mvgPath, rule: .nonZero)
            try recorder.draw(list: child, transform: .identity, opacity: opacity)
            try recorder.restore()
            let scene = try await renderer.compile(recorder.finish())
            let trace = MVGFrameTrace()
            let tile = try await MVGFrameTrace.$current.withValue(trace) {
                try await renderer.render(scene, request: page)
            }
            return (pixels(tile.texture), trace.directGlyphBatches)
        }
        let full = try await render(0)
        let clipped = try await render(60)
        XCTAssertGreaterThan(full.1, 0)
        XCTAssertGreaterThan(clipped.1, 0)
        var expected = full.0
        for row in 0..<80 {
            let start = row * 384 * 4
            expected[start..<(start + 60 * 4)] = ArraySlice(repeating: 0, count: 60 * 4)
        }
        XCTAssertTrue(expected != full.0 && expected.contains { $0 > 0 })
        XCTAssertTrue(clipped.0 == expected)
        let fractional = try await render(60.5)
        let translucent = try await render(60, opacity: 0.5)
        XCTAssertEqual(fractional.1, 0)
        XCTAssertEqual(translucent.1, 0)
    }

    func testDocumentScopeAndFrozenOutlineCache() throws {
        let ct = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        let a = CoreTextFontProvider(), b = CoreTextFontProvider()
        let first = try a.fontID(for: ct), second = try b.fontID(for: ct)
        XCTAssertNotEqual(first, second)
        let descriptor = FontDescriptor(family: "Helvetica", face: nil, variations: [:])
        let resolved = try a.resolve(descriptor)
        for _ in 0..<100 {
            XCTAssertEqual(try a.fontID(for: ct), first)
            XCTAssertEqual(try b.fontID(for: ct), second)
            XCTAssertEqual(try a.resolve(descriptor), resolved)
            XCTAssertThrowsError(try b.outline(font: first, glyph: 2))
        }
        let metrics = try a.metrics(for: first)
        XCTAssertEqual(metrics.ascent, CTFontGetAscent(ct) / 24, accuracy: 0.00001)
        XCTAssertThrowsError(try a.resolve(.init(family: "Missing-MVG-Face-123", face: nil, variations: [:])))
        XCTAssertThrowsError(try a.resolve(.init(family: "Helvetica", face: nil, variations: ["xxxx": 1])))
        XCTAssertThrowsError(try a.register(data: Data(), faceIndex: 0))
        XCTAssertThrowsError(try a.register(data: Data([1, 2, 3]), faceIndex: 0))
        let url = try XCTUnwrap(CTFontCopyAttribute(ct, kCTFontURLAttribute) as? URL)
        let data = try Data(contentsOf: url)
        let privateID = try a.register(data: data, faceIndex: 0)
        XCTAssertEqual(try a.register(data: data, faceIndex: 0), privateID)
        XCTAssertNotEqual(try b.register(data: data, faceIndex: 0), privateID)
        XCTAssertThrowsError(try a.register(data: data, faceIndex: Int.max))
        let snapshot = try a.snapshot(for: [first])
        var c: UniChar = 65, g = CGGlyph()
        XCTAssertTrue(CTFontGetGlyphsForCharacters(ct, &c, &g, 1))
        for _ in 0..<100 { XCTAssertFalse(try XCTUnwrap(snapshot.outline(.init(UInt32(g)), in: first)).isEmpty) }
        XCTAssertEqual(try a.conversions(first), 1)
    }

    func testFontScopeAndAtlasRebuildAfterClose() async throws {
        let line = text("ABC😀")
        let list: DisplayList
        weak var closed: CoreTextFontProvider?
        do {
            let owner = CoreTextFontProvider()
            closed = owner
            let runs = try owner.makeLayoutAdapter().extract(line, lineToUser: baseline).shaped.runs
            let ids = Set(runs.map(\.font))
            let lease = try owner.snapshot(for: ids)
            let other = CoreTextFontProvider()
            XCTAssertThrowsError(try other.snapshot(for: ids))
            XCTAssertThrowsError(try ResourceTable(scope: other.scope, images: [], fonts: lease, maxImageBytes: 0))
            let foreign = try MVGRecorder(bounds: bounds, resources: other.resources(for: []))
            let text = try TextBlob(drawingOnly: runs, fonts: lease)
            XCTAssertThrowsError(try foreign.draw(text: text, paint: .init(fill: .solid(.init(1, 1, 1))))) {
                XCTAssertEqual($0 as? MVGError, .invalidResource)
            }
            list = try recordLine(line, provider: owner)
            XCTAssertEqual(list.resources.scope, owner.scope)
            XCTAssertEqual(list.resources.fonts?.fonts, ids)
        }
        XCTAssertNil(closed)
        let renderer = try MVGRenderer()
        let first = try await renderer.renderOutput(list, options: request())
        let expected = pixels(first.texture)
        XCTAssertTrue(expected.contains { $0 != 0 })
        await renderer.evictAtlas()
        let rebuilt = try await renderer.renderOutput(list, options: request())
        XCTAssertEqual(pixels(rebuilt.texture), expected)
    }

    func testActualRunsClustersAndFrame() throws {
        let provider = CoreTextFontProvider()
        let adapter = try provider.makeLayoutAdapter()
        let string = "office e\u{301} 中文 مرحبا 😀"
        let line = text(string)
        let result = try adapter.extract(line, lineToUser: baseline)
        XCTAssertEqual(result.sourceUTF16, 0..<string.utf16.count)
        XCTAssertEqual(result.baseline, Point2D(8, 48))
        let native = CTLineGetGlyphRuns(line) as! [CTRun]
        XCTAssertEqual(result.shaped.runs.count, native.count)
        XCTAssertGreaterThan(Set(result.shaped.runs.map(\.font)).count, 1)
        for (run, source) in zip(result.shaped.runs, native) {
            let attrs = CTRunGetAttributes(source) as NSDictionary
            XCTAssertEqual(run.font, try provider.fontID(for: attrs[kCTFontAttributeName] as! CTFont))
            var points = [CGPoint](repeating: .zero, count: run.glyphs.count)
            CTRunGetPositions(source, CFRange(location: 0, length: points.count), &points)
            for (p, raw) in zip(run.glyphs, points) {
                XCTAssertEqual(run.runToUser.mapPoint(p.position), baseline.mapPoint(.init(raw.x, raw.y)))
            }
        }
        XCTAssertFalse(result.shaped.caretStops.isEmpty)
        let boundaries = Set(string.indices.map { $0.utf16Offset(in: string) } + [string.utf16.count])
        for stop in result.shaped.caretStops { XCTAssertTrue(boundaries.contains(stop.sourceUTF16), "caret \(stop.sourceUTF16)") }
        for cluster in result.shaped.clusters {
            let run = result.shaped.runs[cluster.runIndex]
            XCTAssertLessThanOrEqual(cluster.glyphRange.upperBound, run.glyphs.count)
        }
        let attributed = NSAttributedString(string: String(repeating: string, count: 8))
        let setter = CTFramesetterCreateWithAttributedString(attributed)
        let frame = CTFramesetterCreateFrame(setter, .init(location: 0, length: 0),
                                             CGPath(rect: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height), transform: nil), nil)
        let snapshot = try adapter.extract(frame, frameToUser: baseline)
        XCTAssertEqual(snapshot.lines.count, CFArrayGetCount(CTFrameGetLines(frame)))
        XCTAssertEqual(snapshot.consumedUTF16.count, CTFrameGetVisibleStringRange(frame).length)
    }

    func testVerticalFrame() async throws {
        let provider = CoreTextFontProvider()
        let string = NSAttributedString(string: "中文AB天地", attributes: [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("PingFangSC-Regular" as CFString, 18, nil),
            .init(kCTVerticalFormsAttributeName as String): true
        ])
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(string),
            .init(location: 0, length: 0), CGPath(rect: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height), transform: nil),
            [kCTFrameProgressionAttributeName: CTFrameProgression.rightToLeft.rawValue] as CFDictionary)
        let transform = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.height)
        let result = try provider.makeLayoutAdapter().extract(frame, frameToUser: transform)
        XCTAssertEqual(result.consumedUTF16.count, string.length)
        var runs = [GlyphRun]()
        for line in result.lines {
            for run in line.shaped.runs {
                XCTAssertEqual(run.orientation, .verticalRightToLeft)
                runs.append(run)
            }
        }
        let context = try XCTUnwrap(CGContext(data: nil, width: 384, height: 80, bitsPerComponent: 8,
                                             bytesPerRow: 1536, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setShouldSmoothFonts(false)
        CTFrameDraw(frame, context)
        // The host supplies separately positioned horizontal digits and
        // ruby lines. Neither may be rotated with the vertical frame.
        for (label, size, x, y) in [("12", 15, 338, 40), ("てん", 9, 359, 64)] {
            let line = text(label, size: CGFloat(size))
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, context)
            let extracted = try provider.makeLayoutAdapter().extract(line,
                lineToUser: transform.translatedBy(x: CGFloat(x), y: CGFloat(y)))
            runs.append(contentsOf: extracted.shaped.runs)
        }
        let recorder = try MVGRecorder(bounds: bounds, resources: provider.resources(for: runs))
        let lease = try provider.snapshot(for: Set(runs.map(\.font)))
        try recorder.draw(text: .init(drawingOnly: runs, fonts: lease), paint: .init(fill: .solid(.init(1, 1, 1))))
        let expected = Array(UnsafeRawBufferPointer(start: context.data, count: 1536 * 80))
        let renderer = try MVGRenderer()
        let list = try recorder.finish()
        for mode in [TextRasterization.automatic, .glyphAtlas, .nativeBitmap] {
            let output = try await renderer.renderOutput(list, options: request(mode))
            let data = pixels(output.texture)
            if mode == .nativeBitmap {
                let trace = MVGFrameTrace()
                let warm = try await MVGFrameTrace.$current.withValue(trace) {
                    try await renderer.renderOutput(list, options: request(mode))
                }
                XCTAssertGreaterThan(trace.instanceCounters.buffered, 0)
                XCTAssertTrue(data == pixels(warm.texture))
            }
            var difference = 0, ink = 0
            for i in stride(from: 3, to: data.count, by: 4) {
                ink += Int(expected[i])
                difference += abs(Int(expected[i]) - Int(data[i]))
            }
            XCTAssertGreaterThan(ink, 0)
            XCTAssertLessThan(Double(difference) / Double(max(ink, 1)), 0.45)
        }
    }

    func testRealLinePixelsAndReleasedProvider() async throws {
        let renderer = try MVGRenderer()
        for (string, size) in [("office e\u{301}", 24), ("中文测试", 26), ("مرحبا", 24), ("Small print", 12), ("😀", 32)] {
            let line = text(string, size: CGFloat(size))
            weak var released: CoreTextFontProvider?
            let list: DisplayList
            do {
                let provider = CoreTextFontProvider()
                released = provider
                list = try recordLine(line, provider: provider)
            }
            XCTAssertNil(released)
            let expected = try reference(line)
            for mode in [TextRasterization.automatic, .glyphAtlas, .nativeBitmap] {
                let output = try await renderer.renderOutput(list, options: request(mode))
                let data = pixels(output.texture)
                var difference = 0, ink = 0, color = 0
                for i in stride(from: 0, to: data.count, by: 4) {
                    ink += Int(expected[i + 3])
                    difference += abs(Int(expected[i + 3]) - Int(data[i + 3]))
                    if data[i] != data[i + 1] { color += 1 }
                }
                XCTAssertGreaterThan(ink, 0)
                let ratio = Double(difference) / Double(max(ink, 1))
                print("CoreText coverage", string, mode, ratio)
                XCTAssertLessThan(ratio, mode == .nativeBitmap ? 0.05 : 0.45, "\(string) \(mode)")
                if string == "😀" { XCTAssertGreaterThan(color, 0) }
            }
        }
    }

    func testOversizedStampBypassesCacheWithoutEvictingSmallGlyphs() throws {
        let pool = try ResourcePool(.init(cpuBytes: 8192, gpuBytes: 1 << 20, inFlight: 1))
        let cache = GlyphAtlasCache(pool: pool)
        let domain = UUID()
        func stamp(_ side: Int) -> Stamp {
            let key = StampKey(domain: domain, glyph: .init(font: .init(scope: .zero, instance: .zero), glyph: 1),
                               linear: .init(Double(side), 0, 0, Double(side)), phase: .init(0, 0),
                               raster: .nativeBitmap, aa: .automatic)
            return cache.stamp(key) {
                Stamp(box: .init(x: 0, y: 0, width: Double(side), height: Double(side)),
                      pixels: Array(repeating: 255, count: side * side), color: false)
            }
        }
        let small = stamp(16)
        let before = pool.snapshot.cpuBytes
        XCTAssertGreaterThan(before, 0)
        XCTAssertNotEqual(stamp(40).id, stamp(40).id)
        XCTAssertEqual(pool.snapshot.cpuBytes, before)
        XCTAssertEqual(stamp(16).id, small.id)
    }

    func testNativeInstanceCacheRespectsPhaseAndLifetime() async throws {
        let renderer = try MVGRenderer()
        let list = try recordLine(text("office e\u{301} 中😀"), provider: CoreTextFontProvider())
        func draw(_ x: Double) async throws -> ([UInt8], MVGFrameTrace) {
            let trace = MVGFrameTrace()
            let options = RenderOptions(canvas: canvas, pageToPixels: .init(translationX: x, y: 0.5),
                                        region: canvas, textRasterization: .nativeBitmap)
            let output = try await MVGFrameTrace.$current.withValue(trace) {
                try await renderer.renderOutput(list, options: options)
            }
            return (pixels(output.texture), trace)
        }
        let first = try await draw(0.25)
        let second = try await draw(0.25)
        XCTAssertGreaterThan(first.1.instanceCounters.boundsQueries, 0)
        XCTAssertEqual(second.1.instanceCounters.boundsQueries, 0)
        XCTAssertGreaterThan(second.1.instanceCounters.positioned, 0)
        XCTAssertGreaterThan(second.1.instanceCounters.buffered, 0)
        XCTAssertTrue(first.0 == second.0)
        XCTAssertTrue(stride(from: 0, to: first.0.count, by: 4).contains { first.0[$0] != first.0[$0 + 1] })
        let shifted = try await draw(0.75)
        XCTAssertEqual(shifted.1.instanceCounters.boundsQueries, 0)
        XCTAssertEqual(shifted.1.instanceCounters.positioned, 0)
        XCTAssertEqual(shifted.1.instanceCounters.buffered, 0)
        XCTAssertFalse(first.0 == shifted.0)
        await renderer.trim()
        XCTAssertEqual(renderer.backend.pool.usage.resident, 0)
        let rebuilt = try await draw(0.75)
        XCTAssertGreaterThan(rebuilt.1.instanceCounters.boundsQueries, 0)
        XCTAssertTrue(shifted.0 == rebuilt.0)
    }

    func testAtlasTilePhaseAndReuse() async throws {
        let renderer = try MVGRenderer()
        let list = try recordLine(text("裁剪 abc 中文 123"), provider: CoreTextFontProvider())
        let matrix = Affine2D(a: 1.25, b: 0, c: 0, d: 1.25, tx: 0.25, ty: 0.5)
        let region = PixelRect(x: 23, y: 13, width: 120, height: 54)
        let full = try await renderer.renderOutput(list, options: .init(canvas: canvas, pageToPixels: matrix,
            region: canvas, textRasterization: .glyphAtlas), indexed: false)
        let tile = try await renderer.renderOutput(list, options: .init(canvas: canvas, pageToPixels: matrix,
            region: region, textRasterization: .glyphAtlas), indexed: true)
        let data = pixels(full.texture), part = pixels(tile.texture)
        let stats = await renderer.atlasStats
        XCTAssertGreaterThan(stats.hits, 0)
        for y in 0..<region.height {
            let offset = ((region.y + y) * canvas.width + region.x) * 4
            let start = y * region.width * 4
            XCTAssertEqual(part[start..<(start + region.width * 4)], data[offset..<(offset + region.width * 4)])
        }
    }

    func testAtlasSeparatesSnapshotRevisionsInOneScope() async throws {
        let renderer = try MVGRenderer()
        for red: UInt8 in [255, 0, 255] {
            let resources = try testResources(red: red)
            let recorder = try MVGRecorder(bounds: bounds, resources: resources)
            try recorder.draw(text: testText([3], [.zero], red: red), paint: .init(fill: .solid(.init(1, 1, 1))))
            let output = try await renderer.renderOutput(recorder.finish(), options: request())
            let data = pixels(output.texture)
            let center = (15 * canvas.width + 7) * 4
            XCTAssertEqual(data[center + 3], 255)
            XCTAssertEqual(data[center], red)
        }
    }

    func testResidentAtlasIncrementalComputeAndTrim() async throws {
        let renderer = try MVGRenderer()
        let provider = CoreTextFontProvider()
        func draw(_ word: String) async throws -> (Int, [UInt8]) {
            let list = try recordLine(text(word), provider: provider)
            let trace = MVGFrameTrace()
            let output = try await MVGFrameTrace.$current.withValue(trace) {
                try await renderer.renderOutput(list, options: request())
            }
            XCTAssertEqual(trace.counters.atlasBytes, 0)
            return (trace.computedGlyphs, pixels(output.texture))
        }
        let first = try await draw("A")
        let partial = try await draw("AB")
        let reused = try await draw("AB")
        XCTAssertGreaterThan(first.0, 0)
        XCTAssertGreaterThan(partial.0, 0)
        XCTAssertEqual(reused.0, 0)
        XCTAssertTrue(partial.1 == reused.1)
        await renderer.trim()
        XCTAssertEqual(renderer.backend.pool.usage.resident, 0)
        let cold = try await draw("AB")
        XCTAssertEqual(cold.0, first.0 + partial.0)
        XCTAssertTrue(cold.1 == reused.1)
    }

    func testAbandonedAtlasDoesNotPublishCoverage() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try MVGRenderer(device: device)
        let list = try recordLine(text("Book"), provider: CoreTextFontProvider())
        let compiled = try await renderer.compile(list)
        let prepared = try await renderer.prepare(compiled, options: request())
        let work = try XCTUnwrap(prepared.storage as? PreparedWork)
        let target = try XCTUnwrap(device.makeTexture(descriptor: work.plan.output.descriptor))
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let ticket = try renderer.encode(prepared, into: target, commandBuffer: command)
        try ticket.abandon()
        let trace = MVGFrameTrace()
        let output = try await MVGFrameTrace.$current.withValue(trace) {
            try await renderer.renderOutput(list, options: request())
        }
        XCTAssertGreaterThan(trace.computedGlyphs, 0)
        XCTAssertTrue(pixels(output.texture).contains { $0 > 0 })
    }

    func testAtlasTransientBudgetFallback() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        // The per-sheet allowance is below 1 MiB. Both the coverage and
        // color runs must still render using the admitted transient surfaces.
        let limited = try MVGRenderer(device: device, budget: .init(gpuBytes: 6 << 20, inFlight: 1, maxRetries: 2))
        let list = try recordLine(text("ABC😀中文"), provider: CoreTextFontProvider())
        let expected = try await renderer.renderOutput(list, options: request())
        for _ in 0..<2 {
            let output = try await limited.renderOutput(list, options: request())
            XCTAssertTrue(pixels(output.texture) == pixels(expected.texture))
        }
        XCTAssertEqual(limited.backend.pool.usage.resident, 0)
        XCTAssertLessThanOrEqual(limited.backend.pool.usage.peak, 6 << 20)
    }

    func testAtlasReuseAndThreeInFlightPages() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let gate = try XCTUnwrap(device.makeSharedEvent())
        let renderer = try MVGRenderer(device: device)
        let provider = CoreTextFontProvider()
        let line = text("AAAAAA")
        var tickets = [EncodedRender]()
        var targets = [any MTLTexture]()
        var pages = Set<UUID>()
        defer { gate.signaledValue = 1 }
        for i in 0..<3 {
            var tint = SIMD4<Float>(0, 0, 0, 1)
            tint[i] = 1
            let list = try recordLine(line, provider: provider, color: RGBA(tint.x, tint.y, tint.z, 1))
            let compiled = try await renderer.compile(list)
            let prepared = try await renderer.prepare(compiled, options: request())
            _ = try await renderer.prepare(compiled, options: request())
            let work = try XCTUnwrap(prepared.storage as? PreparedWork)
            XCTAssertEqual(work.plan.atlases.count, 1)
            let page = try XCTUnwrap(work.plan.atlases.first?.page)
            XCTAssertEqual(page.instances.count, 6)
            XCTAssertEqual(page.generation, i)
            pages.insert(page.id)
            let texture = try XCTUnwrap(device.makeTexture(descriptor: work.plan.output.descriptor))
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            if i == 0 { command.encodeWaitForEvent(gate, value: 1) }
            tickets.append(try renderer.encode(prepared, into: texture, commandBuffer: command))
            command.commit()
            targets.append(texture)
            await renderer.evictAtlas()
        }
        XCTAssertEqual(pages.count, 3)
        XCTAssertEqual(renderer.backend.pool.usage.inFlight, 3)
        let stats = await renderer.atlasStats
        XCTAssertGreaterThanOrEqual(stats.hits, 18)
        gate.signaledValue = 1
        for (i, ticket) in tickets.enumerated() {
            try await ticket.completion()
            let data = pixels(targets[i])
            XCTAssertTrue(stride(from: i, to: data.count, by: 4).contains { data[$0] > 0 })
            XCTAssertFalse(stride(from: (i + 1) % 3, to: data.count, by: 4).contains { data[$0] > 0 })
        }
        XCTAssertEqual(renderer.backend.pool.usage.resident, 0)
    }
}

extension CoreTextFontProvider {
    func resources(for runs: [GlyphRun]) throws -> ResourceTable {
        try ResourceTable(scope: scope, images: [], fonts: snapshot(for: Set(runs.map(\.font))), maxImageBytes: 0)
    }
}

extension CoreTextTests {
    func testMixedChineseBookPage() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let page = Rect2D(x: 0, y: 0, width: 768, height: 1024)
        let content = NSMutableAttributedString(string: "")
        func append(_ string: String, _ name: String, _ size: CGFloat) {
            content.append(NSAttributedString(string: string, attributes: [
                .init(kCTFontAttributeName as String): CTFontCreateWithName(name as CFString, size, nil)
            ]))
        }
        append("第三章　河流与城市的边界\n", "PingFangSC-Semibold", 32)
        append("River and City   /   1924–2024\n\n", "TimesNewRomanPS-ItalicMT", 18)
        let paragraphs = [
            "天还没有完全亮，渡口边的早点铺已经支起了炉子。河上铺着薄薄一层雾，远处的船只只剩下暗色的轮廓。顺着石阶走到水面，可以看见前一天留下的水线，比今天清晨的河面高了两指。",
            "从旧地图上看，穿过城南的那条小街恰好是旧时的堤岸。街巷向河边伸展，房屋的正面却大多朝着内街。沿岸的仓库有两扇门，一扇通向水路，另一扇通向赶集的人群。",
            "档案馆保存着一册轮船时刻表。每一栏都印着抵达、停靠和出发的时间，边上还有铅笔写下的潮汐记录。同一段航程，顺水与逆水相差将近半天。这些细节解释了为什么城里的集市总在午后开张。",
            "铁路通车以后，车站附近渐渐形成了新的商业中心。货物不再需要经过码头转运，沿江几座大仓库陆续腾空。后来其中一座被改成学校，孩子们从高大的拱窗里望出去，就能看见对岸的山。",
            "桥梁把两岸接在了一起，也改变了人们感知距离的方式。以前从家到市场要等两班船，现在只要步行十分钟。老渡船依旧停在旧码头旁边，每年汛期才会有人把它拖到上游检修。",
            "河流仍然按照季节改变自己的宽度。春天水位缓慢上涨，夏天河滩完全没入水下，到了秋末又渐渐露出细沙和卵石。新修的步道顺着这些起伏分成三层，各有不同的用途。",
            "傍晚时分，桥下开始有人垂钓。跑步的人沿着高处的树荫折返，游客则停在石栏边拍照。河面倒映着刚刚亮起的街灯，偶尔有一艘货船驶过，把光影拉成长长的碎片。",
            "城市的变化很难用一条明确的分界线来概括。如果我们把不同年代的地图叠放在一起，就会发现许多已经消失的河湾仍然留在今天的道路、街区和地名之中。"
        ]
        for (i, paragraph) in paragraphs.enumerated() {
            append("　　" + paragraph + "\n", i == 2 ? "PingFangSC-Medium" : "PingFangSC-Regular", 20)
        }
        let request = try RenderRequest(pageToPixels: .init(scaleX: 2, y: 2),
                                        region: .init(x: 0, y: 0, width: 1536, height: 2048))
        func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
        let start = now()
        let renderer = try MVGRenderer(device: device)
        let provider = CoreTextFontProvider()
        func makePage() throws -> (DisplayList, Double, Int, Int, Int, Int) {
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(content),
                .init(location: 0, length: 0), CGPath(rect: CGRect(x: 0, y: 0, width: 672, height: 928),
                                                     transform: nil), nil)
            let layout = try provider.makeLayoutAdapter().extract(frame, frameToUser:
                .init(a: 1, b: 0, c: 0, d: -1, tx: 48, ty: 976))
            let runs = layout.lines.flatMap { $0.shaped.runs }
            let ids = Set(runs.map(\.font))
            let laidOut = now()
            let recorder = try MVGRecorder(bounds: page, resources: provider.resources(for: runs))
            try recorder.draw(path: page.mvgPath, paint: .init(fill: .solid(.init(1, 1, 1))))
            let blob = try TextBlob(drawingOnly: runs, fonts: provider.snapshot(for: ids))
            try recorder.draw(text: blob, paint: .init(fill: .solid(.init(0, 0, 0))))
            let list = try recorder.finish()
            return (list, laidOut, layout.consumedUTF16.count, layout.lines.count, ids.count,
                    runs.reduce(0) { $0 + $1.glyphs.count })
        }
        let (list, laidOut, consumed, lines, fonts, glyphs) = try makePage()
        let recorded = now()
        let scene = try await renderer.compile(list)
        let compiled = now()
        let first = try await renderer.prepare(scene, request: request)
        let ready = now()
        let tile = try await renderer.submit(first).result()
        let end = now()
        XCTAssertEqual(consumed, content.length)
        XCTAssertGreaterThanOrEqual(fonts, 3)
        let bytes = pixels(tile.texture)
        for region in [100..<180, 1200..<1400] {
            XCTAssertTrue(region.contains { y in
                (96..<1440).contains { x in bytes[(1536 * y + x) * 4] < 100 }
            })
        }
        print("MVG book chars=\(content.string.count) glyphs=\(glyphs) lines=\(lines) fonts=\(fonts)")
        print("MVG book first_ms=\(end-start) setup_layout=\(laidOut-start) record=\(recorded-laidOut) compile=\(compiled-recorded) prepare=\(ready-compiled) submit_wait=\(end-ready)")
        var full = [Double](), redraw = [Double](), replay = [Double](), gpu = [Double]()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let target = try XCTUnwrap(device.makeTexture(descriptor: Surface(width: 1536, height: 2048).descriptor))
        let external = try await renderer.prepare(scene, options: request.options())
        for _ in 0..<20 {
            let begin = now()
            let fresh = try await renderer.compile(makePage().0)
            _ = try await renderer.render(fresh, request: request)
            let t = now()
            full.append(t - begin)
            _ = try await renderer.render(scene, request: request)
            let next = now()
            _ = try await renderer.submit(first).result()
            let done = now()
            redraw.append(next - t)
            replay.append(done - next)
            // External RGBA8 commands expose GPU timestamps without the public BGRA resolve.
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let ticket = try renderer.encode(external, into: target, commandBuffer: command)
            command.commit()
            try await ticket.completion()
            if command.gpuEndTime > command.gpuStartTime, command.gpuStartTime > 0 {
                gpu.append((command.gpuEndTime - command.gpuStartTime) * 1000)
            }
        }
        for (label, values) in [("layout_to_gpu", full), ("redraw", redraw), ("prepared", replay), ("gpu_rgba", gpu)] {
            let sorted = values.sorted()
            if sorted.isEmpty {
                print("MVG book \(label) unavailable")
                continue
            }
            print("MVG book \(label) n=\(sorted.count) p50_ms=\(sorted[(sorted.count - 1) / 2]) p95_ms=\(sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1])")
        }
        // Optional readback artifact. Keep PNG encoding outside all timing intervals.
        if let filename = ProcessInfo.processInfo.environment["MVG_BOOK_PNG"] {
            XCTAssertEqual(tile.texture.pixelFormat, .bgra8Unorm)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
            let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
            let info = CGBitmapInfo.byteOrder32Little.union(.init(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
            let image = try XCTUnwrap(CGImage(width: tile.texture.width, height: tile.texture.height,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: tile.texture.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info, provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            print("MVG book PNG=\(url.path)")
        }
    }
}
