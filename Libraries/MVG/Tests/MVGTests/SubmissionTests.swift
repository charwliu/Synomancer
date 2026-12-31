import QuartzCore
import struct GraphicsCore.ColorStop
import enum GraphicsCore.Brush
import enum GraphicsCore.ColorSpace
import struct GraphicsCore.ResourceTable
import struct GraphicsCore.ImageID
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.PathElement2D
import CoreGraphics
import Metal
import XCTest
@_spi(PDFReplay) @_spi(EBook) @testable import MVG

private func options(_ size: Int = 32) -> RenderOptions {
    let rect = PixelRect(x: 0, y: 0, width: size, height: size)
    return .init(canvas: rect, pageToPixels: .identity, region: rect)
}

private func makeList(_ size: Int = 32, count: Int = 1) throws -> DisplayList {
    let bounds = Rect2D(x: 0, y: 0, width: Double(size), height: Double(size))
    let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
    for _ in 0..<count { try recorder.fill(bounds.mvgPath, paint: .solid(.white), rule: .nonZero) }
    return try recorder.finish()
}

private func target(_ device: any MTLDevice, size: Int = 32) throws -> any MTLTexture {
    try XCTUnwrap(device.makeTexture(descriptor: Surface(width: size, height: size).descriptor))
}

private func pixels(_ texture: any MTLTexture) -> [UInt32] {
    var result = [UInt32](repeating: 0, count: texture.width * texture.height)
    result.withUnsafeMutableBytes {
        texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    }
    return result
}

private func expect(_ expected: MVGError, _ run: () async throws -> Void,
                    file: StaticString = #filePath, line: UInt = #line) async {
    do {
        try await run()
        XCTFail("Expected \(expected)", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? MVGError, expected, file: file, line: line)
    }
}

final class SubmissionTests: XCTestCase, @unchecked Sendable {
    func testSharedPageBandsAndPadding() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        guard device.hasUnifiedMemory, device.supportsFamily(.apple4) else {
            throw XCTSkip("Linear render targets require Apple GPU family 4 or newer")
        }
        let renderer = try MVGRenderer(device: device)
        let scene = try await renderer.compile(makeList(35))
        func part(_ y: Int, _ height: Int) throws -> RenderRequest {
            try RenderRequest(pageToPixels: .identity,
                              region: PixelRegion(x: 0, y: y, width: 35, height: height))
        }
        let invalid = try await renderer.renderShared(scene, bands: [part(0, 13), part(14, 21)])
        XCTAssertNil(invalid)
        let pool = renderer.backend.pool
        let before = pool.usage.pinned
        var tile = try await renderer.renderShared(scene, bands: [part(0, 13), part(13, 22)])
        let storage = try XCTUnwrap(tile?.texture.buffer)
        XCTAssertEqual(tile?.region.height, 35)
        let stride = try XCTUnwrap(tile?.texture.bufferBytesPerRow)
        XCTAssertGreaterThanOrEqual(stride, 35 * 4)
        tile = nil
        XCTAssertGreaterThan(pool.usage.pinned, before)
        for y in 0..<35 {
            let row = storage.contents().advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            XCTAssertTrue((0..<35).allSatisfy { row[$0] == 0xffffffff })
        }
    }

    func testViewportBlitRejectsOverlapAndOutOfBounds() async throws {
        let renderer = try MVGRenderer(device: XCTUnwrap(MTLCreateSystemDefaultDevice()))
        let scene = try await renderer.compile(makeList(35))
        let region = try PixelRegion(x: 0, y: 0, width: 35, height: 35)
        let tile = try await renderer.render(scene, request: RenderRequest(pageToPixels: .identity, region: region))
        let top = try PixelRegion(x: 0, y: 0, width: 35, height: 17)
        let bottom = try PixelRegion(x: 0, y: 17, width: 35, height: 18)
        await expect(.invalidGeometry) {
            _ = try await renderer.stitch(width: 35, height: 35, parts: [(tile, top, 0, 0), (tile, bottom, 0, 16)])
        }
        await expect(.invalidGeometry) {
            let outside = try PixelRegion(x: 0, y: 18, width: 35, height: 18)
            _ = try await renderer.stitch(width: 35, height: 35, parts: [(tile, top, 0, 0), (tile, outside, 0, 17)])
        }
    }

    func testSharedRecordAndCancellation() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let prepared = try await renderer.prepare(renderer.compile(makeList()), options: options())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let first = try target(device)
        let a = try renderer.encode(prepared, into: first, commandBuffer: command)
        XCTAssertEqual(command.status, .notEnqueued)
        await expect(.invalidSubmission) { try await a.completion() }
        let alias = try XCTUnwrap(first.makeTextureView(pixelFormat: .rgba8Unorm))
        XCTAssertThrowsError(try renderer.encode(prepared, into: alias, commandBuffer: command)) {
            XCTAssertEqual($0 as? MVGError, .invalidTarget)
        }
        XCTAssertEqual(renderer.backend.pool.usage.inFlight, 1)
        XCTAssertThrowsError(try renderer.encode(prepared, into: first, commandBuffer: command))
        XCTAssertThrowsError(try renderer.encode(prepared, into: target(device, size: 16), commandBuffer: command))
        let b = try renderer.encode(prepared, into: target(device), commandBuffer: command)
        XCTAssertEqual(a.state, .encoded)
        XCTAssertEqual(renderer.backend.pool.usage.inFlight, 2)
        command.commit()
        XCTAssertThrowsError(try a.abandon())
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await b.completion()
        }
        do { try await cancelled.value; XCTFail() } catch is CancellationError {}
        try await a.completion()
        try await b.completion()
        try await a.completion()
        XCTAssertEqual(b.state, .completed)
        XCTAssertEqual(pixels(first)[15], 0xffffffff)
        XCTAssertEqual(renderer.backend.pool.usage.resident, 0)
        XCTAssertThrowsError(try renderer.encode(prepared, into: first, commandBuffer: command))
        let unretained = try XCTUnwrap(queue.makeCommandBufferWithUnretainedReferences())
        XCTAssertThrowsError(try renderer.encode(prepared, into: first, commandBuffer: unretained))
    }

    func testAbandonAndDroppedBuffer() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let prepared = try await renderer.prepare(renderer.compile(makeList()), options: options())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let a = try renderer.encode(prepared, into: target(device), commandBuffer: command)
        let b = try renderer.encode(prepared, into: target(device), commandBuffer: command)
        try b.abandon()
        try a.abandon()
        await expect(.abandoned) { try await a.completion() }
        XCTAssertEqual(b.state, .abandoned)
        XCTAssertThrowsError(try renderer.encode(prepared, into: target(device), commandBuffer: command))
        let dropped = try autoreleasepool {
            try renderer.encode(prepared, into: target(device), commandBuffer: XCTUnwrap(queue.makeCommandBuffer()))
        }
        XCTAssertEqual(dropped.state, .abandoned)
        XCTAssertEqual(renderer.backend.pool.usage.inFlight, 0)
        XCTAssertEqual(renderer.backend.pool.usage.resident, 0)
    }

    func testTileFeedbackSurvivesNewRecordingButNotTrim() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device, budget: .init(gpuBytes: 32 << 20, inFlight: 1, maxRetries: 0))
        // 17 full-size paths need 4352 slots. Only the page clip, so start at the
        // original 4096-slot minimum and deliberately exercise GPU feedback.
        let first = try makeList(256, count: 17)
        await expect(.capacityExceeded) { _ = try await renderer.render(first, options: options(256)) }
        let next = try makeList(256, count: 17)
        XCTAssertNotEqual(first.id, next.id)
        let output = try await renderer.renderOutput(next, options: options(256))
        XCTAssertEqual(pixels(output.texture)[128 * 256 + 128], 0xffffffff)
        await renderer.trim()
        await expect(.capacityExceeded) {
            _ = try await renderer.render(makeList(256, count: 17), options: options(256))
        }
    }

    func testPDFPaperFoldingRequiresExactClipsAndOpaquePaper() {
        func fold(edge: Float = 32, ink: RGBA = .white, split: Bool = false) -> Scene {
            let page = VectorPath.rect(0, 0, 32, 32)
            var scene = Scene()
            scene.beginClip(page)
            scene.fill(page, with: .solid(ink))
            scene.beginClip(.rect(0, 0, edge, 32))
            if split { scene.endClip(); scene.beginClip(page) }
            scene.fill(.rect(2, 3, 22, 1), with: .solid(RGBA(0, 0, 0)))
            scene.endClip()
            scene.endClip()
            DirectText.foldPaper(&scene, width: 32, height: 32)
            return scene
        }
        XCTAssertEqual(fold().background, .white)
        XCTAssertEqual(fold().draws.count, 1)
        XCTAssertEqual(fold(edge: 31.99).draws.count, 6)
        XCTAssertEqual(fold(ink: RGBA(1, 1, 1, 0.5)).draws.count, 6)
        XCTAssertEqual(fold(split: true).draws.count, 8)
    }

    func testPDFGeometryRetryKeepsIndependentStageCounts() throws {
        let hint = GrowthHint()
        hint.increase(after: 1, failed: [0: .init(flags: 4, required: .init(lines: 12_345))])
        hint.increase(after: 2, failed: [0: .init(flags: 1, required: .init(bins: 8_765))])
        hint.increase(after: 4, failed: [0: .init(flags: 2, required: .init(tiles: 16_789))])
        hint.increase(after: 8, failed: [0: .init(flags: 8, required: .init(segments: 22_222))])
        // A late completion from the first attempt cannot shrink a later reservation.
        hint.increase(after: 1, failed: [0: .init(flags: 4, required: .init(lines: 9_000))])
        let retry = try XCTUnwrap(hint.snapshot.batches[0])
        var scene = Scene()
        scene.fill(.rect(0, 0, 32, 32), with: .solid(.white))
        let encoding = try Encoding(scene, images: [])
        let arena = try Arena(encoding, width: 32, height: 32, background: .clear,
                              growth: retry.factor, capacityHint: .init(required: retry.required),
                              compactPDF: true, stages: retry.flags)
        XCTAssertEqual(Array(arena.config[15...19]), [12_345, 8_765, 16_789, 22_222, 22_222])
        XCTAssertThrowsError(try Arena(encoding, width: 32, height: 32, background: .clear,
                                       capacityHint: .init(required: .init(segments: 20_000_000)),
                                       compactPDF: true)) { error in
            guard case VectorError.capacityExceeded = error else { return XCTFail("Expected workspace limit") }
        }
    }

    func testVerticalPDFChartKeepsEarlierOverflow() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let bounds = Rect2D(x: 0, y: 0, width: 1024, height: 2048)
        let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
        try recorder.save()
        try recorder.clip(Rect2D(x: 4, y: 8, width: 1016, height: 2032).mvgPath, rule: .nonZero)
        var bars = [PathElement2D]()
        for y in stride(from: 0, to: 1024, by: 2) {
            bars += Rect2D(x: 0, y: Double(y), width: 1024, height: 1).mvgPath
        }
        try recorder.fill(bars, paint: .solid(.white), rule: .nonZero)
        var path: [PathElement2D] = [.move(.init(512, 0))]
        for i in 1...10240 { path.append(.line(.init(512, Double(i) / 5))) }
        try recorder.stroke(path, paint: .solid(.white), style: .init(width: 2))
        try recorder.restore()
        let compiled = try await renderer.compilePDF(recorder.finish())
        let request = try RenderRequest.pdfPage(pageToPixels: .identity,
            region: PixelRegion(x: 0, y: 0, width: 1024, height: 2048))
        let prepared = try await renderer.prepare(compiled, request: request)
        XCTAssertEqual(prepared.work.plan.batches.count, 2)
        let output = try await renderer.submit(prepared).result()
        let data = pixels(output.texture)
        let feedback = prepared.work.hint.snapshot.batches
        XCTAssertGreaterThan(feedback[0]?.required.segments ?? 0, 0)
        XCTAssertNil(data.indices.first { i in
            let x = i % 1024, y = i / 1024
            let painted = (511...512).contains(x) || (y < 1024 && y.isMultiple(of: 2))
            let inside = (4..<1020).contains(x) && (8..<2040).contains(y)
            return data[i] != (inside && painted ? UInt32.max : 0)
        })
    }

    func testPDFChartBandsShareScratchAndPreservePixels() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let width = 2048, height = 768
        let bounds = Rect2D(x: 0, y: 0, width: Double(width), height: Double(height))
        for separate in [false, true] {
            let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
            var path = [PathElement2D]()
            for y in [0, 384] {
                for x in stride(from: 0, to: width, by: 2) {
                    let bar = Rect2D(x: Double(x), y: Double(y + 8), width: 1, height: 368).mvgPath
                    if separate { try recorder.fill(bar, paint: .solid(.white), rule: .nonZero) }
                    else { path += bar }
                }
            }
            if !separate { try recorder.fill(path, paint: .solid(.white), rule: .nonZero) }
            // A single continuous contour crosses every band. Its even-odd
            // hole must not turn into a second opaque draw when partitioned.
            var band: [PathElement2D] = [.move(.init(0, 378))]
            for x in 1...16384 { band.append(.line(.init(Double(x) / 8, 378))) }
            band += [.line(.init(2048, 390)), .line(.init(0, 390)), .close]
            band += Rect2D(x: 170, y: 382, width: 1700, height: 4).mvgPath
            try recorder.fill(band, paint: .solid(.white), rule: .evenOdd)
            let list = try recorder.finish()
            let request = try RenderRequest.pdfPage(pageToPixels: .identity,
                region: PixelRegion(x: 0, y: 0, width: width, height: height))
            func measure(_ split: Bool) async throws -> ([UInt32], Int) {
                let driver = try MVGRenderer(device: device)
                let compiled = try await (split ? driver.compilePDF(list) : driver.compile(list))
                let preparing = CACurrentMediaTime()
                let prepared = try await driver.prepare(compiled, request: request)
                let prepareMS = (CACurrentMediaTime() - preparing) * 1000
                let plan = prepared.work.plan
                XCTAssertEqual(plan.batches.count > 1, split)
                let first = try await driver.submit(prepared).result()
                let peak = await driver.usage().peakGPUBytes
                let bytes = pixels(first.texture)
                let feedback = prepared.work.hint.snapshot
                let allocation = try driver.backend.allocation(for: plan, growth: feedback.factor, external: false,
                    request: request, batchGrowth: feedback.batches)
                if split {
                    let shared = try XCTUnwrap(allocation.sharedLength)
                    XCTAssertLessThan(shared, allocation.arenas.reduce(0) { $0 + $1.length })
                    let counts = allocation.arenas.map { $0.base + $0.offset(.bump) }
                    XCTAssertEqual(Set(counts).count, counts.count)
                    XCTAssertEqual(Set(allocation.arenas.map { $0.base + $0.offset(.reduced2) }).count, 1)
                }
                var times = [Double]()
                for _ in 0..<5 {
                    let start = CACurrentMediaTime()
                    let repeatTile = try await driver.submit(prepared).result()
                    times.append((CACurrentMediaTime() - start) * 1000)
                    XCTAssertTrue(pixels(repeatTile.texture) == bytes)
                }
                print("chart stage3 separate=\(separate) split=\(split) batches=\(plan.batches.count) bytes=\(allocation.bytes) scratch=\(allocation.sharedLength ?? allocation.arenas[0].length) peak=\(peak) prepare_ms=\(prepareMS) median_ms=\(times.sorted()[2])")
                if split {
                    let r = try PixelRegion(x: 293, y: 81, width: 1357, height: 621)
                    let local = try await driver.prepare(compiled, request: .pdfPage(pageToPixels: .identity, region: r))
                    let tile = try await driver.submit(local).result()
                    let crop = pixels(tile.texture)
                    XCTAssertNil(crop.indices.first { crop[$0] != bytes[($0 / r.width + r.y) * width + $0 % r.width + r.x] })
                }
                return (bytes, allocation.bytes)
            }
            let single = try await measure(false)
            let grouped = try await measure(true)
            XCTAssertLessThan(grouped.1, single.1)
            let limit = 11 << 20
            XCTAssertGreaterThan(single.1, limit)
            let bounded = try MVGRenderer(device: device, budget: .init(gpuBytes: limit, inFlight: 1, maxRetries: 6))
            let compact = try await bounded.prepare(bounded.compilePDF(list), request: request)
            let result = try await bounded.submit(compact).result()
            let usage = await bounded.usage()
            XCTAssertLessThanOrEqual(usage.peakGPUBytes, limit)
            XCTAssertTrue(pixels(result.texture) == grouped.0)
            XCTAssertTrue(grouped.0 == single.0)
            XCTAssertNil(grouped.0.indices.first { i in
                let x = i % width, y = i / width
                let inBar = x.isMultiple(of: 2) && (8..<376).contains(y % 384)
                let inBand = (378..<390).contains(y) && !((170..<1870).contains(x) && (382..<386).contains(y))
                return grouped.0[i] != (inBar || inBand ? UInt32.max : 0)
            })
        }
    }

    func testPDFLongChartUsesGPUCounts() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let size = 1536
        let bounds = Rect2D(x: 0, y: 0, width: Double(size), height: Double(size))
        let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
        var bars = [PathElement2D]()
        for x in stride(from: 1, to: size, by: 3) {
            bars += Rect2D(x: Double(x), y: 1, width: 1, height: Double(size - 2)).mvgPath
        }
        try recorder.fill(bars, paint: .solid(.white), rule: .nonZero)
        let renderer = try MVGRenderer(device: device, budget: .init(gpuBytes: 16 << 20, inFlight: 1, maxRetries: 1))
        let compiled = try await renderer.compilePDF(recorder.finish())
        let request = try RenderRequest.pdfPage(pageToPixels: .identity,
                                               region: .init(x: 0, y: 0, width: size, height: size))
        let prepared = try await renderer.prepare(compiled, request: request)
        func allocation() throws -> AllocationPlan {
            let (growth, batches) = prepared.work.hint.snapshot
            return try renderer.backend.allocation(for: prepared.work.plan, growth: growth,
                external: false, request: request, batchGrowth: batches)
        }
        let cold = try allocation()
        func render() async throws -> [UInt32] {
            let output = try await renderer.submit(prepared).result()
            return pixels(output.texture)
        }
        let first = try await render()
        let warm = try allocation()
        let feedback = prepared.work.hint.snapshot
        let demand = try XCTUnwrap(feedback.batches[0]?.required)
        XCTAssertEqual(feedback.factor, 2)
        XCTAssertGreaterThan(demand.segments, Int(cold.arenas[0].config[18]))
        XCTAssertEqual(Int(warm.arenas[0].config[18]), demand.segments)
        XCTAssertEqual(warm.arenas[0].config[15], cold.arenas[0].config[15])
        XCTAssertLessThanOrEqual(warm.bytes, 16 << 20)
        let repeated = try await render()
        XCTAssertTrue(repeated == first)
        XCTAssertEqual(prepared.work.hint.value, 2)

        // Independent integer geometry: opaque white bars, transparent gutters.
        let mismatch = first.indices.first { pixel in
            let y = pixel / size
            let inside = y > 0 && y < size - 1 && pixel % size % 3 == 1
            return first[pixel] != (inside ? UInt32.max : 0)
        }
        XCTAssertNil(mismatch)
        // A new visible region must not inherit the full page's segment count.
        let region = try PixelRegion(x: 275, y: 113, width: 256, height: 192)
        let viewport = try RenderRequest.pdfPage(pageToPixels: .identity, region: region)
        let local = try await renderer.prepare(compiled, request: viewport)
        XCTAssertTrue(local.work.hint.snapshot.batches.isEmpty)
        let tile = try await renderer.submit(local).result()
        let crop = pixels(tile.texture)
        XCTAssertNil(crop.indices.first { i in
            crop[i] != first[(region.y + i / region.width) * size + region.x + i % region.width]
        })
        let localPlan = try renderer.backend.allocation(for: local.work.plan, growth: local.work.hint.value,
            external: false, request: viewport, batchGrowth: local.work.hint.snapshot.batches)
        XCTAssertLessThan(localPlan.bytes, warm.bytes)
        print("PDF visible chart bytes=\(localPlan.bytes)")
        print("PDF chart bytes cold=\(cold.bytes) warm=\(warm.bytes) scratch=\(warm.arenas.map(\.length)) growth=\(prepared.work.hint.value)")
    }

    func testPDFCoverReservesEnoughTilesOnFirstSubmission() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device, budget: .init(gpuBytes: 32 << 20, inFlight: 1, maxRetries: 0))
        // Full-page clip, paper, background and foreground need four tile layers.
        let list = try makeList(640, count: 3)
        let compiled = try await renderer.compilePDF(list)
        let request = try RenderRequest.pdfPage(pageToPixels: .identity,
                                               region: .init(x: 0, y: 0, width: 640, height: 640))
        let prepared = try await renderer.prepare(compiled, request: request)
        let batch = try XCTUnwrap(prepared.work.plan.batches.first)
        let shape = ScratchCapacity.Shape(batch)
        XCTAssertEqual(shape.pdfTiles, 4 * 40 * 40)
        XCTAssertLessThan(shape.estimate.tiles, shape.pdfTiles)
        let output = try await renderer.submit(prepared).result()
        XCTAssertEqual(pixels(output.texture)[320 * 640 + 320], 0xffffffff)
    }

    func testNestedClipEstimateHonorsTightBudget() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let bounds = Rect2D(x: 0, y: 0, width: 512, height: 512)
        let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
        let small = Rect2D(x: 1, y: 1, width: 32, height: 32)
        for _ in 0..<6 { try recorder.clip(small.mvgPath, rule: .nonZero) }
        try recorder.fill(small.mvgPath, paint: .solid(.white), rule: .nonZero)
        let list = try recorder.finish()
        let probe = try MVGRenderer(device: device)
        let scene = try await probe.prepare(probe.compile(list), options: options(512))
        let plan = try XCTUnwrap(scene.storage as? PreparedWork).plan
        let baseline = try AllocationPlan(plan, device: device, growth: 1, external: false)
        let expanded = try probe.backend.allocation(for: plan, growth: 1, external: false)
        XCTAssertGreaterThan(expanded.bytes, baseline.bytes)
        let shape = ScratchCapacity.Shape(try XCTUnwrap(plan.batches.first))
        XCTAssertEqual(shape.depth, 7) // Six explicit clips plus the page bounds.
        let history = ScratchHistory()
        let estimate = history.capacity(for: shape)
        XCTAssertGreaterThan(estimate.tiles, 4096)
        XCTAssertGreaterThan(estimate.blend, 4096)
        history.record(shape, tiles: 0, blend: estimate.blend + 256)
        XCTAssertEqual(history.capacity(for: shape).tiles, estimate.tiles)
        XCTAssertEqual(history.capacity(for: shape).blend, estimate.blend + 256)

        let limited = try MVGRenderer(device: device, budget: .init(gpuBytes: baseline.bytes, inFlight: 1, maxRetries: 0))
        let output = try await limited.renderOutput(list, options: options(512))
        XCTAssertEqual(pixels(output.texture)[16 * 512 + 16], 0xffffffff)
        XCTAssertLessThanOrEqual(limited.backend.pool.usage.peak, baseline.bytes)
    }

    func testOverflowAndRetry() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device, budget: .init(gpuBytes: 128 << 20, inFlight: 1, maxRetries: 5))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let list = try makeList(256, count: 50)
        let compiled = try await renderer.compile(list)
        let output = try target(device, size: 256)
        var attempts = 0
        for _ in 0..<6 {
            let prepared = try await renderer.prepare(compiled, options: options(256))
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let ticket = try renderer.encode(prepared, into: output, commandBuffer: command)
            command.commit()
            attempts += 1
            do {
                try await ticket.completion()
                break
            } catch MVGError.capacityExceeded {
                XCTAssertEqual(ticket.state, .failed)
                await expect(.capacityExceeded) { try await ticket.completion() }
            }
        }
        XCTAssertGreaterThan(attempts, 1)
        XCTAssertEqual(pixels(output)[256 * 128 + 128], 0xffffffff)
        let managed = try await MVGRenderer(device: device).renderOutput(list, options: options(256))
        XCTAssertTrue(pixels(output) == pixels(managed.texture))
        let noRetry = try MVGRenderer(device: device, budget: .init(gpuBytes: 128 << 20, inFlight: 1, maxRetries: 0))
        await expect(.capacityExceeded) { _ = try await noRetry.render(list, options: options(256)) }
        XCTAssertEqual(noRetry.backend.pool.usage.resident, 0)
    }

    func testHardBudgetAndPinnedOutput() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let probe = try MVGRenderer(device: device)
        let list = try makeList()
        let scene = try await probe.prepare(probe.compile(list), options: options())
        let plan = try XCTUnwrap(scene.storage as? PreparedWork).plan
        let size = try AllocationPlan(plan, device: device, growth: 1, external: false)
        let renderer = try MVGRenderer(device: device, budget: .init(gpuBytes: size.bytes, inFlight: 1, maxRetries: 0))
        let pool = renderer.backend.pool
        var held: RasterTile? = try await renderer.render(list, options: options())
        let measured = try target(device).allocatedSize
        XCTAssertEqual(pool.usage.pinned, measured > 0 ? measured : size.outputBytes)
        XCTAssertGreaterThan(pool.usage.pinned, 0)
        await expect(.busy) { _ = try await renderer.render(list, options: options()) }
        XCTAssertNotNil(held)
        held = nil
        XCTAssertEqual(pool.usage.resident, 0)
        let command = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
        let ticket = try renderer.encode(scene, into: target(device), commandBuffer: command)
        await expect(.busy) { _ = try await renderer.render(list, options: options()) }
        XCTAssertThrowsError(try renderer.encode(scene, into: target(device), commandBuffer: command))
        try ticket.abandon()
        XCTAssertEqual(pool.usage.resident, 0)
        XCTAssertLessThanOrEqual(pool.usage.peak, size.bytes)
        let small = try MVGRenderer(device: device, budget: .init(gpuBytes: 1, inFlight: 1, maxRetries: 0))
        await expect(.capacityExceeded) { _ = try await small.render(list, options: options()) }
        XCTAssertEqual(small.backend.pool.usage.peak, 0)
    }
}

private func layered(_ count: Int, unique: Bool, opacity: Double? = nil) throws -> DisplayList {
    let ids = try (0..<(unique ? count : 2)).map { try ImageID(scope: .zero, key: String($0), revision: 0) }
    let pixels = try ids.enumerated().map { try testImage($1, red: $0.isMultiple(of: 2) ? 0 : 255) }
    let images = try ResourceTable(scope: .zero, images: pixels, fonts: nil, maxImageBytes: ids.count * 16)
    let bounds = Rect2D(x: 0, y: 0, width: 32, height: 32)
    let r = try MVGRecorder(bounds: bounds, resources: images)
    try r.save()
    try r.clip(Rect2D(x: 2.5, y: 3.25, width: 28, height: 24).mvgPath, rule: .nonZero)
    if let opacity { try r.beginLayer(.init(bounds: bounds, opacity: opacity)) }
    try r.setFillOpacity(0.08)
    for i in 0..<count {
        try r.draw(image: ids[i % ids.count], in: Rect2D(x: Double(i % 24), y: Double(i % 15), width: 9, height: 16))
    }
    if opacity != nil { try r.endLayer() }
    try r.restore()
    return try r.finish()
}

extension SubmissionTests {
    func testOrderedBatchBoundaries() async throws {
        let renderer = try MVGRenderer()
        let cases: [(Int, Double?)] = [
            (63, nil), (64, nil), (65, nil), (129, nil),
            (73, 1), (65, 0.5), (129, 0.5)
        ]
        for (count, opacity) in cases {
            let list = try layered(count, unique: true, opacity: opacity)
            let scene = try await renderer.prepare(renderer.compile(list), options: options())
            let plan = try XCTUnwrap(scene.storage as? PreparedWork).plan
            XCTAssertEqual(plan.batches.filter { $0.previous != nil }.count, (count - 1) / 64)
            XCTAssertTrue(plan.batches.allSatisfy { $0.inputs.count <= 64 })
            let output = try await renderer.renderOutput(list, options: options())
            let reference = try await renderer.renderOutput(layered(count, unique: false, opacity: opacity), options: options())
            let a = pixels(output.texture), b = pixels(reference.texture)
            XCTAssertGreaterThan(a[16 * 32 + 16], 0)
            XCTAssertEqual(a[0], 0)
            let peak = zip(a, b).reduce(0) { peak, pair in
                var difference = peak
                for shift in [0, 8, 16, 24] {
                    let x = Int((pair.0 >> shift) & 255), y = Int((pair.1 >> shift) & 255)
                    difference = max(difference, abs(x - y))
                }
                return difference
            }
            XCTAssertLessThanOrEqual(peak, 1, "Image count \(count)")
        }
        XCTAssertEqual(renderer.backend.pool.usage.inFlight, 0)
    }

    func testSharedBufferReleasesAllSlotsBeforeWakingWaiters() async throws {
        let pool = try ResourcePool(.init(gpuBytes: 100, inFlight: 2, maxRetries: 0))
        try pool.external(35)
        try pool.external(35)
        pool.submitted(70, count: 2)
        let pending = Task { try await pool.acquire(90, priority: .visible) }
        let deadline = ContinuousClock.now + .seconds(2)
        while pool.waiterCount == 0 && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(pool.waiterCount, 1)
        pool.finish(70, submitted: true, count: 2)
        try await pending.value
        XCTAssertEqual(pool.usage.inFlight, 1)
        XCTAssertEqual(pool.usage.submitted, 0)
        XCTAssertEqual(pool.usage.pinned, 90)
        pool.finish(90, submitted: false)
        XCTAssertEqual(pool.usage.resident, 0)
    }

    func testPriorityQueueAndCancellation() async throws {
        let pool = try ResourcePool(.init(gpuBytes: 100, inFlight: 1, maxRetries: 0))
        try pool.external(70)
        pool.submitted(70)
        let low = Task { try await pool.acquire(40, priority: .prefetch) }
        while pool.waiterCount < 1 { await Task.yield() }
        let high = Task { try await pool.acquire(50, priority: .visible) }
        while pool.waiterCount < 2 { await Task.yield() }
        let cancel = Task { try await pool.acquire(30, priority: .visible) }
        while pool.waiterCount < 3 { await Task.yield() }
        cancel.cancel()
        do { try await cancel.value; XCTFail() } catch is CancellationError {}
        XCTAssertEqual(pool.waiterCount, 2)
        pool.finish(70, submitted: true)
        try await high.value
        XCTAssertEqual(pool.usage.pinned, 50)
        await expect(.busy) { try await low.value }
        pool.finish(50, submitted: false)
        XCTAssertEqual(pool.usage.resident, 0)
    }

    func testThreeSlotsAndThousandEncodes() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let budget = MVGBudget(gpuBytes: 32 << 20, inFlight: 3, maxRetries: 1)
        let renderer = try MVGRenderer(device: device, budget: budget)
        let queues = try (0..<2).map { _ in try XCTUnwrap(device.makeCommandQueue()) }
        let outputs = try (0..<3).map { _ in try target(device) }
        let scene = try await renderer.prepare(renderer.compile(makeList()), options: options())
        let pool = renderer.backend.pool
        for start in stride(from: 0, to: 1000, by: 3) {
            let count = min(3, 1000 - start)
            let commands = try (0..<count).map { try XCTUnwrap(queues[$0 % 2].makeCommandBuffer()) }
            let tickets = try commands.enumerated().map { i, command in
                try renderer.encode(scene, into: outputs[i], commandBuffer: command)
            }
            XCTAssertEqual(pool.usage.inFlight, count)
            for i in commands.indices.reversed() {
                if (start + i) % 17 == 0 { try tickets[i].abandon() }
                else { commands[i].commit() }
            }
            for i in commands.indices {
                if (start + i) % 17 == 0 { XCTAssertEqual(tickets[i].state, .abandoned) }
                else {
                    try await tickets[i].completion()
                    XCTAssertEqual(pixels(outputs[i])[0], 0xffffffff)
                }
            }
            XCTAssertEqual(pool.usage.inFlight, 0)
            XCTAssertEqual(pool.usage.resident, 0)
        }
        XCTAssertLessThanOrEqual(pool.usage.peak, budget.gpuBytes)
        print("MVG 1000 encodes, peak reserved bytes", pool.usage.peak)
    }
}

extension SubmissionTests {
    func testSubmittedLeaseSurvivesWaiterCancellation() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device, budget: .init(gpuBytes: 8 << 20, inFlight: 1, maxRetries: 0))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let list = try makeList()
        let prepared = try await renderer.prepare(renderer.compile(list), options: options())
        let gate = try XCTUnwrap(device.makeSharedEvent())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        command.encodeWaitForEvent(gate, value: 1)
        let ticket = try renderer.encode(prepared, into: target(device), commandBuffer: command)
        command.commit()
        defer { gate.signaledValue = 1 }
        XCTAssertEqual(ticket.state, .submitted)
        let pool = renderer.backend.pool
        let waiter = Task { try await ticket.completion() }
        let next = Task { try await renderer.render(list, options: options()) }
        let deadline = ContinuousClock.now + .seconds(2)
        while pool.waiterCount == 0 && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(pool.waiterCount, 1)
        waiter.cancel()
        do { try await waiter.value; XCTFail() } catch is CancellationError {}
        XCTAssertEqual(pool.usage.submitted, 1)
        XCTAssertGreaterThan(pool.usage.transient, 0)
        gate.signaledValue = 1
        try await ticket.completion()
        _ = try await next.value
        XCTAssertEqual(pool.usage.submitted, 0)
        XCTAssertEqual(pool.usage.transient, 0)
    }
}

extension SubmissionTests {
    func testVectorGlyphCoverageSurvivesSubmission() async throws {
        let renderer = try MVGRenderer()
        let bounds = Rect2D(x: 0, y: 0, width: 32, height: 32)
        // Glyph 1 supplies only an outline. A bitmap lookup cannot succeed.
        let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
        try recorder.draw(text: testText([1], [.init(0.25, 0.5)]), paint: .init(fill: .solid(.init(1, 1, 1))))
        let compiled = try await renderer.compile(recorder.finish())
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let canvas = options().canvas
        for scale in [1.0, 1.5] {
            let matrix = Affine2D(scaleX: scale, y: scale)
            let shape = try MVGRecorder(bounds: bounds, resources: testResources())
            try shape.fill(Rect2D(x: 2.25, y: 10.5, width: 5, height: 10).mvgPath, paint: .solid(.white), rule: .nonZero)
            let reference = try await renderer.renderOutput(shape.finish(), options: .init(
                canvas: canvas, pageToPixels: matrix, region: canvas))
            for aa in CoverageSampling.allCases {
                let request = RenderOptions(canvas: canvas, pageToPixels: matrix, region: canvas,
                                            antialiasing: aa, textRasterization: .outline)
                let prepared = try await renderer.prepare(compiled, options: request)
                let plan = try XCTUnwrap(prepared.storage as? PreparedWork).plan
                XCTAssertFalse(plan.surfaces.contains { $0.upload != nil })
                let command = try XCTUnwrap(queue.makeCommandBuffer())
                let result = try target(device)
                let ticket = try renderer.encode(prepared, into: result, commandBuffer: command)
                command.commit()
                try await ticket.completion()
                if aa == .singleSample {
                    let expected: [UInt32] = (0..<1024).map { i in
                        let x = (Double(i % 32) + 0.5) / scale
                        let y = (Double(i / 32) + 0.5) / scale
                        return (2.25..<7.25).contains(x) && (10.5..<20.5).contains(y) ? 0xffff_ffff : 0
                    }
                    XCTAssertEqual(pixels(result), expected)
                } else {
                    XCTAssertTrue(pixels(result) == pixels(reference.texture), "Coverage changed at \(scale)x, \(aa)")
                }
            }
        }
    }
}

extension SubmissionTests {
    func testRequestValidationAndOwnership() async throws {
        XCTAssertThrowsError(try MVGBudget(cpuBytes: 0, gpuBytes: 1, inFlight: 1))
        XCTAssertThrowsError(try MVGBudget(cpuBytes: 1, gpuBytes: 0, inFlight: 1))
        XCTAssertThrowsError(try MVGBudget(cpuBytes: 1, gpuBytes: 1, inFlight: 0))
        XCTAssertThrowsError(try PixelRegion(x: .max, y: 0, width: 1, height: 1))
        XCTAssertThrowsError(try PixelRegion(x: 0, y: 0, width: 1, height: 0))
        let area = try PixelRegion(x: -16, y: 0, width: 32, height: 32)
        XCTAssertThrowsError(try RenderRequest(pageToPixels: .init(scaleX: 0, y: 1), region: area))
        let request = try RenderRequest(pageToPixels: .identity, region: area)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let scene = try await renderer.compile(makeList())
        XCTAssertEqual(try scene.intersecting(scene.bounds), [0])
        XCTAssertEqual(try scene.intersecting(.init(x: 40, y: 40, width: 2, height: 2)), [])
        let prepared = try await renderer.prepare(scene, request: request)
        let other = try MVGRenderer(device: device)
        await expect(.deviceMismatch) { _ = try await other.submit(prepared) }
        await expect(.invalidTarget) { _ = try await renderer.submit(prepared, target: target(device)) }
        let tile = try await renderer.render(scene, request: request)
        XCTAssertEqual(tile.region, area)
        XCTAssertEqual(tile.texture.pixelFormat, .bgra8Unorm)
        let data = pixels(tile.texture)
        XCTAssertEqual(data[8 * 32 + 4], 0)
        XCTAssertEqual(data[8 * 32 + 24], 0xffffffff)
    }

    func testSharedTicketAndOutputLifetime() async throws {
        let renderer = try MVGRenderer()
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 0, y: 0, width: 32, height: 32))
        var retained: (any MTLTexture)?
        do {
            let scene = try await renderer.compile(makeList())
            let before = await renderer.usage()
            _ = try await renderer.compile(makeList())
            let prepared = try await renderer.prepare(scene, request: request)
            let ticket = try await renderer.submit(prepared)
            async let first = ticket.result()
            async let second = ticket.result()
            let (a, b) = try await (first, second)
            XCTAssertTrue(a.texture === b.texture)
            ticket.cancel()
            let again = try await ticket.result()
            XCTAssertTrue(again.texture === a.texture)
            retained = again.texture
            await renderer.trim()
            let live = await renderer.usage()
            XCTAssertGreaterThan(live.cpuBytes, 0)
            XCTAssertGreaterThan(before.cpuBytes, 0)
            XCTAssertGreaterThan(live.gpuBytes, 0)
            XCTAssertEqual(live.inFlight, 0)
            XCTAssertGreaterThan(live.peakGPUBytes, live.gpuBytes)
            _ = try await renderer.submit(prepared).result()
        }
        await renderer.trim()
        let pinned = await renderer.usage()
        XCTAssertGreaterThan(pinned.gpuBytes, 0)
        XCTAssertEqual(pixels(try XCTUnwrap(retained))[0], 0xffffffff)
        retained = nil
        for _ in 0..<100 {
            let u = await renderer.usage()
            if u.gpuBytes == 0 && u.cpuBytes == 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let end = await renderer.usage()
        XCTAssertEqual(end.cpuBytes, 0)
        XCTAssertEqual(end.gpuBytes, 0)
        XCTAssertEqual(end.peakCPUBytes, pinned.peakCPUBytes)
        XCTAssertEqual(end.peakGPUBytes, pinned.peakGPUBytes)
    }

    func testWaiterCancellationIsIndependent() async throws {
        let ticket = RenderTicket()
        let waiter = Task { try await ticket.result() }
        let other = Task { try await ticket.result() }
        await Task.yield()
        waiter.cancel()
        do { _ = try await waiter.value; XCTFail("cancelled waiter succeeded") }
        catch is CancellationError {}
        ticket.finish(.failure(MVGError.gpuFailure))
        ticket.cancel()
        await expect(.gpuFailure) { _ = try await other.value }
        await expect(.gpuFailure) { _ = try await ticket.result() }
        let cancelled = RenderTicket()
        cancelled.cancel()
        cancelled.cancel()
        cancelled.finish(.failure(MVGError.gpuFailure))
        do { _ = try await cancelled.result(); XCTFail("cancelled ticket succeeded") }
        catch is CancellationError {}
    }

    func testCPUAndGPULimits() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let cpu = try MVGRenderer(device: device, budget: .init(cpuBytes: 1, gpuBytes: 16 << 20, inFlight: 1))
        await expect(.capacityExceeded) { _ = try await cpu.compile(makeList()) }
        let usage = await cpu.usage()
        XCTAssertEqual(usage.cpuBytes, 0)
        let renderer = try MVGRenderer(device: device, budget: .init(cpuBytes: 1 << 20, gpuBytes: 1, inFlight: 1))
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 0, y: 0, width: 32, height: 32))
        let scene = try await renderer.compile(makeList())
        let prepared = try await renderer.prepare(scene, request: request)
        await expect(.capacityExceeded) { _ = try await renderer.submit(prepared) }
        let failed = await renderer.usage()
        XCTAssertEqual(failed.inFlight, 0)
        XCTAssertEqual(failed.gpuBytes, 0)
        XCTAssertGreaterThan(failed.cpuBytes, 0)
    }

    func testBatchGrowthPreservesSuccessfulSiblings() {
        let hint = GrowthHint()
        hint.increase(after: 1, failed: [2: .init(flags: 2), 4: .init(flags: 4)])
        let first = hint.snapshot
        hint.increase(after: 2, failed: [4: .init(flags: 16, commands: 10240, blend: 512)])
        hint.increase(after: 1, failed: [4: .init(flags: 4)])
        XCTAssertEqual(first.batches, [2: .init(factor: 2, flags: 2), 4: .init(factor: 2, flags: 4)])
        XCTAssertEqual(hint.snapshot.batches, [2: .init(factor: 2, flags: 2), 4: .init(factor: 4, flags: 20, commands: 10240, blend: 512)])
        XCTAssertEqual(hint.value, 4)
    }

    func testOwnedRetryAndHostTarget() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let scene = try await renderer.compile(makeList(256, count: 50))
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 0, y: 0, width: 256, height: 256))
        let prepared = try await renderer.prepare(scene, request: request)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 256,
                                                                  height: 256, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let output = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let result = try await renderer.submit(prepared, target: output).result()
        XCTAssertTrue(result.texture === output)
        XCTAssertEqual(pixels(output)[128 * 256 + 128], 0xffffffff)
        XCTAssertGreaterThan(prepared.work.hint.value, 1)
        let usage = await renderer.usage()
        XCTAssertEqual(usage.gpuBytes, 0)
        XCTAssertEqual(usage.inFlight, 0)
    }

    func testFourSamplesAndOutputSpaces() async throws {
        let renderer = try MVGRenderer()
        let bounds = Rect2D(x: 0, y: 0, width: 32, height: 32)
        let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
        try recorder.fill(Rect2D(x: 0.25, y: 0, width: 30, height: 32).mvgPath,
                          paint: .solid(.init(1, 0, 0, 0.5)), rule: .nonZero)
        let compiled = try await renderer.compile(recorder.finish())
        let area = try PixelRegion(x: 0, y: 0, width: 32, height: 32)
        let tile = try await renderer.render(compiled, request: .init(pageToPixels: .identity, region: area, sampling: .msaa4))
        let data = pixels(tile.texture)
        XCTAssertEqual(Int(data[128] >> 24), 96, accuracy: 1)
        XCTAssertEqual(Int((data[129] >> 16) & 255), 128, accuracy: 1)
        XCTAssertEqual(data[129] & 255, 0)
        for p3 in [false, true] {
            let request = try RenderRequest(pageToPixels: .identity, region: area, output: p3 ? ColorSpace.displayP3 : .linearSRGB)
            let result = try await renderer.render(compiled, request: request)
            XCTAssertEqual(result.texture.pixelFormat, .rgba16Float)
            var values = [Float16](repeating: 0, count: 4)
            values.withUnsafeMutableBytes {
                result.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(4, 4, 1, 1), mipmapLevel: 0)
            }
            XCTAssertEqual(Float(values[0]), p3 ? 0.459 : 0.5, accuracy: 0.005)
            XCTAssertEqual(Float(values[1]), p3 ? 0.100 : 0, accuracy: 0.005)
            XCTAssertEqual(Float(values[3]), 0.5, accuracy: 0.005)
        }
    }
}

extension SubmissionTests {
    func testPublicSubmissionStressAndTrim() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let budget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 32 << 20, inFlight: 3)
        let renderer = try MVGRenderer(device: device, budget: budget)
        do {
            let list = try makeList()
            let scene = try await renderer.compile(list)
            let cold = await renderer.usage()
            _ = try await renderer.compile(list)
            let warm = await renderer.usage()
            XCTAssertEqual(cold.cpuBytes, warm.cpuBytes)
            let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 0, y: 0, width: 32, height: 32))
            let prepared = try await renderer.prepare(scene, request: request)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for lane in 0..<3 {
                    group.addTask {
                        for index in stride(from: lane, to: 1000, by: 3) {
                            let ticket = try await renderer.submit(prepared)
                            if index == 0 { await renderer.trim() }
                            if index % 17 == 0 { ticket.cancel() }
                            do {
                                let result = try await ticket.result()
                                XCTAssertEqual(pixels(result.texture)[0], 0xffffffff)
                            } catch is CancellationError { XCTAssertEqual(index % 17, 0) }
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
        await renderer.trim()
        for _ in 0..<200 {
            let usage = await renderer.usage()
            if usage.inFlight == 0 && usage.cpuBytes == 0 && usage.gpuBytes == 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let end = await renderer.usage()
        XCTAssertEqual(end.cpuBytes, 0)
        XCTAssertEqual(end.gpuBytes, 0)
        XCTAssertEqual(end.inFlight, 0)
        XCTAssertLessThanOrEqual(end.peakCPUBytes, budget.cpuBytes)
        XCTAssertLessThanOrEqual(end.peakGPUBytes, budget.gpuBytes)
        print("MVG 1000 ticket submissions", end)
    }

    func testIntersectingUsesOriginalCommandIndices() async throws {
        let bounds = Rect2D(x: 0, y: 0, width: 64, height: 64)
        let left = Rect2D(x: 0, y: 0, width: 16, height: 16)
        let right = Rect2D(x: 32, y: 0, width: 16, height: 16)
        let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
        try recorder.clip(bounds.mvgPath, rule: .nonZero)
        try recorder.beginLayer(.init(bounds: left, opacity: 1, mask: .alpha(photo)))
        for _ in 0..<3 { try recorder.fill(left.mvgPath, paint: .solid(.white), rule: .nonZero) }
        try recorder.endLayer()
        try recorder.fill(right.mvgPath, paint: .solid(.white), rule: .nonZero)
        let scene = try await MVGRenderer().compile(recorder.finish())
        XCTAssertEqual(try scene.intersecting(right), [0, 6])
        XCTAssertEqual(try scene.intersecting(left), [0, 1, 2, 3, 4, 5])
    }
}

extension SubmissionTests {
    func testSharedBitmapChargesAndStagingAdmission() throws {
        let resources = try testResources()
        let image = try resources.image(photo).mvgImage()
        let images = [ObjectIdentifier(image): image]
        let bytes = image.bytesPerRow * image.height
        let pool = try ResourcePool(.init(cpuBytes: bytes + 32, gpuBytes: 1, inFlight: 1))
        XCTAssertThrowsError(try pool.retainCPU(16, images: images, staging: 17)) {
            XCTAssertEqual($0 as? MVGError, .capacityExceeded)
        }
        do {
            let first = try pool.retainCPU(16, images: images)
            let second = try pool.retainCPU(16, images: images)
            try withExtendedLifetime((first, second)) {
                XCTAssertEqual(pool.snapshot.cpuBytes, bytes + 32)
                XCTAssertThrowsError(try pool.retainCPU(1)) { XCTAssertEqual($0 as? MVGError, .busy) }
            }
        }
        XCTAssertEqual(pool.snapshot.cpuBytes, 0)
        XCTAssertEqual(pool.snapshot.peakCPUBytes, bytes + 32)
    }
}

extension SubmissionTests {
    func testAdmissionDistinguishesBusyAndPermanentLimits() throws {
        let budget = try MVGBudget(cpuBytes: 100, gpuBytes: 100, inFlight: 2)
        func expect(_ result: MVGAdmission, _ required: Int, pinned: Int = 0, transient: Int = 0,
                    active: Int = 0, submitted: Int = 0, external: Bool = false) throws {
            let actual = try budget.admission(requiredBytes: required, pinnedBytes: pinned,
                                              transientBytes: transient, inFlight: active,
                                              submitted: submitted, external: external)
            XCTAssertEqual(actual, result)
        }
        try expect(.capacityExceeded, Int.max)
        try expect(.resourceBusy, 40, pinned: 70)
        try expect(.resourceBusy, 40, pinned: 70, transient: 30, active: 1, submitted: 1)
        try expect(.wait, 30, pinned: 70, transient: 30, active: 1, submitted: 1)
        try expect(.admit, 30, pinned: 70)
        try expect(.admit, 40)
        try expect(.wait, 40, transient: 70, active: 1, submitted: 1)
        try expect(.resourceBusy, 40, transient: 70, active: 1, submitted: 1, external: true)
        try expect(.resourceBusy, 1, active: 2)
        try expect(.wait, 1, active: 2, submitted: 1)
        try expect(.resourceBusy, 1, active: 2, submitted: 1, external: true)
        do {
            try expect(.admit, 1, pinned: 1, transient: Int.max, active: 1, submitted: 1)
            XCTFail("Invalid accounting accepted")
        } catch MVGError.invalidState {}
    }
}

extension SubmissionTests {
    func testGradientCosts() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let profile = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData()) as Data
        let area = Rect2D(x: 0, y: 0, width: 256, height: 256)
        let output = try target(device, size: 256)
        for (label, count, space) in [("uniform", 2, ColorSpace.sRGB), ("dense", 1025, .sRGB),
                                      ("ICC", 65, .icc(profile: Array(profile)))] {
            var stops = [ColorStop]()
            for i in 0..<count {
                let value = Double(i % 2)
                stops.append(try .init(offset: Double(i) / Double(count - 1),
                                       color: .init(.init(value, 0, 1 - value, 1), in: space)))
            }
            let brush = Brush.gradient(.init(geometry: .linear(start: .zero, end: .init(256, 0)),
                                             stops: stops, interpolation: space, spread: .pad, toUser: .identity))
            let recorder = try MVGRecorder(bounds: area, resources: testResources())
            try recorder.draw(path: area.mvgPath, paint: .init(fill: brush))
            let scene = try await renderer.compile(recorder.finish())
            var cpu = [Double](), gpu = [Double]()
            var bytes = 0
            for iteration in 0...5 {
                let start = ProcessInfo.processInfo.systemUptime
                let prepared = try await renderer.prepare(scene, options: options(256))
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                let plan = try XCTUnwrap(prepared.storage as? PreparedWork).plan
                let encoding = try XCTUnwrap(plan.batches.first?.encoding)
                bytes = (encoding.ramps.count + encoding.knots.count) * 4
                let command = try XCTUnwrap(queue.makeCommandBuffer())
                let ticket = try renderer.encode(prepared, into: output, commandBuffer: command)
                command.commit()
                try await ticket.completion()
                if iteration > 0 {
                    cpu.append(elapsed * 1000)
                    if command.gpuEndTime > command.gpuStartTime, command.gpuStartTime > 0 {
                        gpu.append((command.gpuEndTime - command.gpuStartTime) * 1000)
                    }
                }
            }
            if label == "dense" { XCTAssertEqual(bytes, (1 + 2 * count) * 4) }
            let part = try await renderer.prepare(scene, options: RenderOptions(canvas: options(256).canvas,
                pageToPixels: .identity, region: .init(x: 37, y: 43, width: 128, height: 128)))
            let tile = try target(device, size: 128)
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let ticket = try renderer.encode(part, into: tile, commandBuffer: command)
            command.commit()
            try await ticket.completion()
            let full = pixels(output), cropped = pixels(tile)
            let differences = cropped.indices.filter { full[($0 / 128 + 43) * 256 + $0 % 128 + 37] != cropped[$0] }
            XCTAssertEqual(differences.count, 0, label)
            let gpuTime = gpu.isEmpty ? "unavailable" : String(gpu.sorted()[gpu.count / 2])
            print("MVG gradient \(label) bytes=\(bytes) prepare_ms=\(cpu.sorted()[2]) gpu_ms=\(gpuTime)")
        }
    }
}

extension SubmissionTests {
    func testLargeVectorPreparationReuseAndTrim() async throws {
        let renderer = try MVGRenderer()
        let scene = try await renderer.compile(makeList(count: 1024))
        let region = try PixelRegion(x: 0, y: 0, width: 32, height: 32)
        let request = try RenderRequest(pageToPixels: .identity, region: region)
        let first = try await renderer.prepare(scene, request: request)
        let charge = await renderer.usage().cpuBytes
        let same = try await renderer.prepare(scene, request: request)
        XCTAssertTrue(first.work === same.work)
        let after = await renderer.usage().cpuBytes
        XCTAssertEqual(charge, after)
        for other in try [
            RenderRequest(pageToPixels: .init(scaleX: 2, y: 1), region: region),
            RenderRequest(pageToPixels: .identity, region: .init(x: 1, y: 0, width: 32, height: 32)),
            RenderRequest(pageToPixels: .identity, region: region, sampling: .msaa4),
            RenderRequest(pageToPixels: .identity, region: region, text: .outlines),
            RenderRequest(pageToPixels: .identity, region: region, output: .displayP3)
        ] {
            let before = try await renderer.prepare(scene, request: request)
            let changed = try await renderer.prepare(scene, request: other)
            XCTAssertFalse(before.work === changed.work)
        }
        let second = try await renderer.compile(makeList(count: 1024))
        let latest = try await renderer.prepare(scene, request: request)
        let different = try await renderer.prepare(second, request: request)
        XCTAssertFalse(latest.work === different.work)
        await renderer.trim()
        let rebuilt = try await renderer.prepare(second, request: request)
        XCTAssertFalse(rebuilt.work === different.work)
    }
}
