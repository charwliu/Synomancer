import GraphicsCore
import GraphicsCoreHB
import Foundation
import ImageIO
import Metal
import XCTest
@_spi(EBook) @testable import MVG

private let canvas = PixelRect(x: 0, y: 0, width: 384, height: 80)
private let bounds = Rect2D(x: 0, y: 0, width: 384, height: 80)
private func request(_ mode: TextRasterization = .glyphAtlas) -> RenderOptions {
    RenderOptions(canvas: canvas, pageToPixels: .identity, region: canvas, textRasterization: mode)
}

func hbRequest(_ size: Double, family: String = "Helvetica") throws -> FontRequest {
    try FontRequest(descriptor: .init(families: [family]), size: size, style: .normal,
                    language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
}

func hbText(_ string: String, size: Double = 24, fonts: HBFonts? = nil) throws -> TextBlob {
    let source = TextIndexMap(string)
    let fonts = try fonts ?? HBSystemFonts.shared.fonts(for: string, families: ["Helvetica"])
    return try fonts.shape(source.range(0..<string.utf8.count, in: .utf8), request: hbRequest(size))
}

private func recordLine(_ string: String, color: RGBA = .white) throws -> DisplayList {
    let blob = try hbText(string)
    let resources = try ResourceTable(scope: HBSystemFonts.shared.scope, images: [], fonts: blob.fonts, maxImageBytes: 0)
    let recorder = try MVGRecorder(bounds: bounds, resources: resources)
    try recorder.concat(.init(translationX: 8, y: 48))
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

final class HarfBuzzTests: XCTestCase, @unchecked Sendable {
    func testMixedScriptsAndVerticalGlyphsSurviveRecording() async throws {
        let string = "A中e\u{301}سلام"
        let source = TextIndexMap(string)
        let input = try source.range(0..<string.utf8.count, in: .utf8)
        let renderer = try MVGRenderer()
        for orientation in [WritingOrientation.horizontal, .verticalRightToLeft] {
            let fonts = try HBSystemFonts.shared.fonts(for: string, families: ["Helvetica"])
            let spec = try FontRequest(descriptor: .init(families: ["Helvetica"]), size: 14,
                style: .normal, language: nil, script: nil, features: FontFeatures([:]), orientation: orientation)
            let blob = try fonts.shape(input, request: spec)
            let mapping = try XCTUnwrap(blob.mapping)
            XCTAssertEqual(mapping.coverage, input)
            XCTAssertFalse(mapping.clusters.contains { $0.source.bounds.lowerBound == 5 })
            XCTAssertGreaterThan(Set(blob.runs.map(\.font)).count, 1)
            let table = try ResourceTable(scope: fonts.scope, images: [], fonts: blob.fonts, maxImageBytes: 0)
            let recorder = try MVGRecorder(bounds: bounds, resources: table)
            try recorder.concat(.init(translationX: 28, y: 20))
            try recorder.draw(text: blob, paint: .init(fill: .solid(.init(1, 1, 1))))
            let tile = try await renderer.renderOutput(recorder.finish(), options: request(), indexed: true)
            XCTAssertTrue(pixels(tile.texture).contains { $0 > 0 })
        }
    }

    func testFontFilesHaveIndependentAtlasIdentities() throws {
        let file = try XCTUnwrap(HBSystemFonts.shared.files.first {
            $0.deletingPathExtension().lastPathComponent.lowercased() == "helvetica"
        })
        let a = try hbText("A", fonts: HBFonts(files: [file]))
        let b = try hbText("A", fonts: HBFonts(files: [file]))
        let face = try XCTUnwrap(a.runs.first?.font)
        XCTAssertNotEqual(face.scope, b.runs.first?.font.scope)
        XCTAssertThrowsError(try b.fonts.face(face))
        let glyph = try XCTUnwrap(a.runs.first?.glyphs.first?.id)
        XCTAssertFalse(try XCTUnwrap(a.fonts.outline(glyph, in: face)).isEmpty)
    }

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
        let child = try recordLine("Ordinary paragraph")
        let page = try RenderRequest.outlinePage(pageToPixels: .identity,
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

    func testOversizedStampBypassesCacheWithoutEvictingSmallGlyphs() throws {
        let pool = try ResourcePool(.init(cpuBytes: 8192, gpuBytes: 1 << 20, inFlight: 1))
        let cache = GlyphAtlasCache(pool: pool)
        let domain = UUID()
        func stamp(_ side: Int) -> Stamp {
            let key = StampKey(domain: domain, glyph: .init(font: .init(scope: .zero, instance: .zero), glyph: 1),
                               linear: .init(Double(side), 0, 0, Double(side)), phase: .init(0, 0),
                               raster: .glyphAtlas, aa: .automatic)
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

    func testAtlasTilePhaseAndReuse() async throws {
        let renderer = try MVGRenderer()
        let list = try recordLine("裁剪 abc 中文 123")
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

    func testResidentInstanceChargeAndReuse() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try MVGRenderer(device: device)
        let compiled = try await renderer.compile(recordLine("Book"))
        let prepared = try await renderer.prepare(compiled, options: request())
        let work = try XCTUnwrap(prepared.storage as? PreparedWork)
        let page = try XCTUnwrap(work.plan.atlases.first?.page)
        let pool = try ResourcePool(MVGBudget(cpuBytes: 8 << 20, gpuBytes: 32 << 20, inFlight: 1))
        let buffer = try XCTUnwrap(device.makeBuffer(length: page.bufferLength, options: .storageModeShared))
        let heap = device.heapBufferSizeAndAlign(length: buffer.length, options: .storageModeShared)
        let estimate = try pageAlignedAllocation(max(heap.size, buffer.length))
        let charge = buffer.allocatedSize > 0 ? buffer.allocatedSize : estimate
        do {
            let sheet = try XCTUnwrap(ResidentGlyphSheet(device: device, pool: pool, page: page))
            let before = pool.usage.pinned
            let entry = try XCTUnwrap(sheet.retain(buffer, for: page))
            XCTAssertGreaterThanOrEqual(entry.bytes, buffer.length)
            XCTAssertEqual(pool.usage.pinned, before + charge)
            XCTAssertTrue(sheet.bind(page, writable: false)?.instances === entry)
            XCTAssertNil(sheet.retain(buffer, for: page))
            XCTAssertEqual(pool.usage.pinned, before + charge)
        }
        XCTAssertEqual(pool.usage.pinned, 0)
        XCTAssertThrowsError(try pageAlignedAllocation(Int.max))
    }

    func testEvictedWindowRetiresOnlyUnreferencedLocalSheets() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let pool = try ResourcePool(MVGBudget(cpuBytes: 4 << 20, gpuBytes: 16 << 20, inFlight: 2))
        let cache = ResidentGlyphCache()
        let box = Rect2D(x: 0, y: 0, width: 32, height: 32)
        func page() -> AtlasPage {
            AtlasPage(id: UUID(), generation: 0, width: 32, height: 32,
                      stamps: [Stamp(box: box, pixels: [], color: false)],
                      indices: [], instances: [], bounds: box, color: false, pageLocal: true)
        }
        let kept = page()
        let first = try XCTUnwrap(cache.bind(kept, device: device, pool: pool))
        first.owner?.publish()
        let one = pool.usage.pinned
        XCTAssertGreaterThan(one, 0)
        var inFlight = cache.bind(page(), device: device, pool: pool)
        inFlight?.owner?.publish()
        XCTAssertTrue(cache.bind(kept, device: device, pool: pool)?.texture === first.texture)
        XCTAssertEqual(pool.usage.pinned, 2 * one)
        withExtendedLifetime(inFlight) {}
        inFlight = nil
        XCTAssertTrue(cache.bind(kept, device: device, pool: pool)?.texture === first.texture)
        XCTAssertEqual(pool.usage.pinned, one)
    }

    func testPageLocalAtlasChargesStandaloneTailTexture() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        // Last sheet of the sheared CID page, a viewport, and a tiny glyph.
        for (width, height) in [(1018, 249), (1017, 96), (31, 8)] {
            let box = Rect2D(x: 0, y: 0, width: Double(width), height: Double(height))
            let stamp = Stamp(box: box, pixels: [], color: false)
            let page = AtlasPage(id: UUID(), generation: 1, width: width, height: height,
                                 stamps: [stamp], indices: [], instances: [], bounds: box,
                                 color: false, pageLocal: true)
            let descriptor = Surface(width: width, height: height, coverageOnly: true).descriptor
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            let limit = try pageAlignedAllocation(device.heapTextureSizeAndAlign(descriptor: descriptor).size)
            let pool = try ResourcePool(MVGBudget(cpuBytes: 1 << 20, gpuBytes: limit * 8, inFlight: 1))
            do {
                let sheet = try XCTUnwrap(ResidentGlyphSheet(device: device, pool: pool, page: page))
                let binding = try XCTUnwrap(sheet.bind(page, writable: true))
                let actual = binding.texture.allocatedSize
                XCTAssertEqual(pool.usage.pinned, actual > 0 ? actual : limit)
                XCTAssertEqual(binding.jobs, [0])
                XCTAssertNil(sheet.bind(page, writable: false))
                sheet.publish()
                let reused = try XCTUnwrap(sheet.bind(page, writable: false))
                XCTAssertTrue(reused.texture === binding.texture)
                XCTAssertTrue(reused.jobs.isEmpty)
            }
            XCTAssertEqual(pool.usage.pinned, 0)
            let small = try ResourcePool(MVGBudget(cpuBytes: 1 << 20, gpuBytes: limit * 8 - 1, inFlight: 1))
            XCTAssertNil(ResidentGlyphSheet(device: device, pool: small, page: page))
            XCTAssertEqual(small.usage.pinned, 0)
        }
    }

    func testResidentAtlasIncrementalComputeAndTrim() async throws {
        let renderer = try MVGRenderer()
        func draw(_ word: String) async throws -> (Int, [UInt8]) {
            let list = try recordLine(word)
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
        let list = try recordLine("Book")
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
        let list = try recordLine("ABC😀中文")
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
        let line = "AAAAAA"
        var tickets = [EncodedRender]()
        var targets = [any MTLTexture]()
        var pages = Set<UUID>()
        defer { gate.signaledValue = 1 }
        for i in 0..<3 {
            var tint = SIMD4<Float>(0, 0, 0, 1)
            tint[i] = 1
            let list = try recordLine(line, color: RGBA(tint.x, tint.y, tint.z, 1))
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

extension HarfBuzzTests {
    func testMixedChineseBookPage() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let page = Rect2D(x: 0, y: 0, width: 768, height: 1024)
        var paragraphsToShape = [(String, String, Double)]()
        func append(_ string: String, _ name: String, _ size: Double) {
            paragraphsToShape.append((string, name, size))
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
        let content = paragraphsToShape.map { $0.0 }.joined()
        func makePage() throws -> (DisplayList, Double, Int, Int, Int, Int) {
            let fonts = try HBSystemFonts.shared.fonts(for: content, families: paragraphsToShape.map { $0.1 })
            var lines = [HBLine]()
            for (string, family, size) in paragraphsToShape {
                let map = TextIndexMap(string)
                lines += try fonts.layout(map.range(0..<string.utf8.count, in: .utf8),
                                          request: hbRequest(size, family: family), extent: 672)
            }
            let laidOut = now()
            let resources = try ResourceTable(scope: fonts.scope, images: [], fonts: fonts, maxImageBytes: 0)
            let recorder = try MVGRecorder(bounds: page, resources: resources)
            try recorder.draw(path: page.mvgPath, paint: .init(fill: .solid(.init(1, 1, 1))))
            var y = 48.0
            for line in lines {
                y += line.ascent
                try recorder.save()
                try recorder.concat(.init(translationX: 48, y: y))
                try recorder.draw(text: line.blob, paint: .init(fill: .solid(.init(0, 0, 0))))
                try recorder.restore()
                y += line.descent + line.leading
            }
            let runs = lines.flatMap { $0.blob.runs }
            return (try recorder.finish(), laidOut, lines.reduce(0) { $0 + $1.consumed.bounds.count },
                    lines.count, Set(runs.map(\.font)).count, runs.reduce(0) { $0 + $1.glyphs.count })
        }
        let (list, laidOut, consumed, lines, fonts, glyphs) = try makePage()
        let recorded = now()
        let scene = try await renderer.compile(list)
        let compiled = now()
        let first = try await renderer.prepare(scene, request: request)
        let ready = now()
        let tile = try await renderer.submit(first).result()
        let end = now()
        XCTAssertEqual(consumed, content.utf8.count)
        XCTAssertGreaterThanOrEqual(fonts, 3)
        let bytes = pixels(tile.texture)
        for region in [100..<180, 1200..<1400] {
            XCTAssertTrue(region.contains { y in
                (96..<1440).contains { x in bytes[(1536 * y + x) * 4] < 100 }
            })
        }
        print("MVG book chars=\(content.count) glyphs=\(glyphs) lines=\(lines) fonts=\(fonts)")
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

extension HarfBuzzTests {
    func testOutlinePageDirectOutputPreservesPremultipliedPixels() async throws {
        let renderer = try MVGRenderer()
        let recorder = try MVGRecorder(bounds: bounds, resources: testResources())
        try recorder.draw(path: Rect2D(x: 13, y: 17, width: 201, height: 41).mvgPath,
                          paint: .init(fill: .solid(.init(1, 0, 0, 0.5))))
        let scene = try await renderer.compile(recorder.finish())
        for quantize in [false, true] {
            for region in [try PixelRegion(x: 0, y: 0, width: 384, height: 80),
                           try PixelRegion(x: 7, y: 19, width: 229, height: 47)] {
                let request = try RenderRequest.outlinePage(pageToPixels: .identity,
                    region: region, quantize: quantize)
                let result = try await renderer.render(scene, request: request)
                XCTAssertTrue(result.texture.usage.contains(.shaderWrite))
                let actual = pixels(result.texture)
                var expected = [UInt8](repeating: 0, count: region.width * region.height * 4)
                for y in 0..<region.height where (17..<58).contains(y + region.y) {
                    for x in 0..<region.width where (13..<214).contains(x + region.x) {
                        let offset = (y * region.width + x) * 4
                        expected[offset + 2] = 128
                        expected[offset + 3] = 128
                    }
                }
                XCTAssertTrue(actual == expected, "Unexpected BGRA or alpha in \(region)")
            }
        }
    }
}
