import struct GraphicsCore.GlyphRun
import struct GraphicsCore.TextSnapshot
import struct GraphicsCore.ResourceSnapshot
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Point2D
import CoreText
import Foundation
import Metal
import XCTest
@testable import MVG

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
    let snapshot = try TextSnapshot(drawingOnly: runs, fonts: provider.snapshot(for: Set(runs.map(\.font))))
    let rgba = SIMD4<Double>(color.value)
    try recorder.draw(text: snapshot, paint: .init(fill: .solid(.init(rgba.x, rgba.y, rgba.z, rgba.w))))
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
            XCTAssertThrowsError(try ResourceSnapshot(scope: other.scope, images: [], fonts: lease, maxImageBytes: 0))
            let foreign = try MVGRecorder(bounds: bounds, resources: other.resources(for: []))
            let text = try TextSnapshot(drawingOnly: runs, fonts: lease)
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
        for mode in [TextRasterization.automatic, .glyphAtlas] {
            let output = try await renderer.renderOutput(list, options: request(mode))
            let data = pixels(output.texture)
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
    func resources(for runs: [GlyphRun]) throws -> ResourceSnapshot {
        try ResourceSnapshot(scope: scope, images: [], fonts: snapshot(for: Set(runs.map(\.font))), maxImageBytes: 0)
    }
}
