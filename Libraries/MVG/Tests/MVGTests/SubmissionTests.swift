import struct GraphicsCore.ImageID
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import enum GraphicsCore.PathElement2D
import CoreGraphics
import Metal
import XCTest
@testable import MVG

private func options(_ size: Int = 32) -> RenderOptions {
    let rect = PixelRect(x: 0, y: 0, width: size, height: size)
    return .init(canvas: rect, pageToPixels: .identity, region: rect)
}

private func makeList(_ size: Int = 32, count: Int = 1) throws -> DisplayList {
    let bounds = Rect2D(x: 0, y: 0, width: Double(size), height: Double(size))
    let recorder = try MVGRecorder(bounds: bounds, resources: Resources())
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

    func testOverflowAndRetry() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device, budget: .init(residentBytes: 128 << 20, maxInFlight: 1, maxRetries: 5))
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
        let noRetry = try MVGRenderer(device: device, budget: .init(residentBytes: 128 << 20, maxInFlight: 1, maxRetries: 0))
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
        let renderer = try MVGRenderer(device: device, budget: .init(residentBytes: size.bytes, maxInFlight: 1, maxRetries: 0))
        let pool = renderer.backend.pool
        var held: RenderedTile? = try await renderer.render(list, options: options())
        let measured = try target(device).allocatedSize
        XCTAssertEqual(pool.usage.pinned, measured > 0 ? measured : size.outputBytes)
        XCTAssertGreaterThan(pool.usage.pinned, 0)
        await expect(.resourceBusy) { _ = try await renderer.render(list, options: options()) }
        XCTAssertNotNil(held)
        held = nil
        XCTAssertEqual(pool.usage.resident, 0)
        let command = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
        let ticket = try renderer.encode(scene, into: target(device), commandBuffer: command)
        await expect(.resourceBusy) { _ = try await renderer.render(list, options: options()) }
        XCTAssertThrowsError(try renderer.encode(scene, into: target(device), commandBuffer: command))
        try ticket.abandon()
        XCTAssertEqual(pool.usage.resident, 0)
        XCTAssertLessThanOrEqual(pool.usage.peak, size.bytes)
        let small = try MVGRenderer(device: device, budget: .init(residentBytes: 1, maxInFlight: 1, maxRetries: 0))
        await expect(.capacityExceeded) { _ = try await small.render(list, options: options()) }
        XCTAssertEqual(small.backend.pool.usage.peak, 0)
    }
}

private struct Images: MVGResources {
    let ids: [ImageID]
    init(_ n: Int) { ids = (0..<n).map { _ in try! ImageID(scope: .zero, key: UUID().uuidString, revision: 0) } }
    func image(_ id: ImageID) throws -> CGImage {
        guard let index = ids.firstIndex(of: id) else { throw MVGError.invalidResource }
        return try Resources(color: CGFloat(index % 2)).image(photo)
    }
    func mask(_ id: MaskID) throws -> DisplayList { throw MVGError.invalidResource }
    func outline(font: FontID, glyph: UInt32) throws -> [PathElement2D]? { nil }
    func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap? { nil }
}

private func layered(_ count: Int, unique: Bool, isolated: Bool = false) throws -> DisplayList {
    let images = Images(unique ? count : 2)
    let bounds = Rect2D(x: 0, y: 0, width: 32, height: 32)
    let r = try MVGRecorder(bounds: bounds, resources: images)
    try r.save()
    try r.clip(Rect2D(x: 2.5, y: 3.25, width: 28, height: 24).mvgPath, rule: .nonZero)
    if isolated { try r.beginLayer(.init(opacity: 0.5)) }
    try r.setFillOpacity(0.08)
    for i in 0..<count {
        try r.drawImage(images.ids[i % images.ids.count], in: Rect2D(x: Double(i % 24), y: Double(i % 15), width: 9, height: 16))
    }
    if isolated { try r.endLayer() }
    try r.restore()
    return try r.finish()
}

extension SubmissionTests {
    func testOrderedBatchBoundaries() async throws {
        let renderer = try MVGRenderer()
        for count in [63, 64, 65, 129] {
            let list = try layered(count, unique: true)
            let scene = try await renderer.prepare(renderer.compile(list), options: options())
            let plan = try XCTUnwrap(scene.storage as? PreparedWork).plan
            XCTAssertEqual(plan.batches.filter { $0.previous != nil }.count, (count - 1) / 64)
            XCTAssertTrue(plan.batches.allSatisfy { $0.inputs.count <= 64 })
            let output = try await renderer.renderOutput(list, options: options())
            let reference = try await renderer.renderOutput(layered(count, unique: false), options: options())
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
        await expect(.capacityExceeded) {
            _ = try await renderer.render(layered(65, unique: true, isolated: true), options: options())
        }
        XCTAssertEqual(renderer.backend.pool.usage.inFlight, 0)
    }

    func testSharedBufferReleasesAllSlotsBeforeWakingWaiters() async throws {
        let pool = try ResourcePool(.init(residentBytes: 100, maxInFlight: 2, maxRetries: 0))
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
        let pool = try ResourcePool(.init(residentBytes: 100, maxInFlight: 1, maxRetries: 0))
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
        await expect(.resourceBusy) { try await low.value }
        pool.finish(50, submitted: false)
        XCTAssertEqual(pool.usage.resident, 0)
    }

    func testThreeSlotsAndThousandEncodes() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let budget = ResourceBudget(residentBytes: 32 << 20, maxInFlight: 3, maxRetries: 1)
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
        XCTAssertLessThanOrEqual(pool.usage.peak, budget.residentBytes)
        print("MVG 1000 encodes, peak reserved bytes", pool.usage.peak)
    }
}

extension SubmissionTests {
    func testSubmittedLeaseSurvivesWaiterCancellation() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device, budget: .init(residentBytes: 8 << 20, maxInFlight: 1, maxRetries: 0))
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
        let recorder = try MVGRecorder(bounds: bounds, resources: Resources())
        try recorder.drawGlyphs(glyphRun([1], [.init(0.25, 0.5)]), paint: .solid(.white))
        let compiled = try await renderer.compile(recorder.finish())
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let canvas = options().canvas
        for scale in [1.0, 1.5] {
            let matrix = Affine2D(scaleX: scale, y: scale)
            let shape = try MVGRecorder(bounds: bounds, resources: Resources())
            try shape.fill(Rect2D(x: 2.25, y: 10.5, width: 5, height: 10).mvgPath, paint: .solid(.white), rule: .nonZero)
            let reference = try await renderer.renderOutput(shape.finish(), options: .init(
                canvas: canvas, pageToPixels: matrix, region: canvas))
            for aa in Antialiasing.allCases {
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
                XCTAssertTrue(pixels(result) == pixels(reference.texture), "Coverage changed at \(scale)x, \(aa)")
            }
        }
    }
}
