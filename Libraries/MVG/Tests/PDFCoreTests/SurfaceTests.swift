import MetalKit
@_spi(PDFRendering) import PDFCore
@_spi(PDFReplay) import PDFRenderer
@testable import PDFViewer
import XCTest

final class SurfaceTests: XCTestCase {
    private let content = "1 0 0 rg 8 10 40 40 re f 0 0 1 rg 48 10 40 40 re f"

    @MainActor private func pixels(_ frame: ScreenFrame) async throws -> [UInt32] {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let engine = try ScreenCompositor(device: device)
        let w = Int(frame.size.width), h = Int(frame.size.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: w, height: h, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let buffer = try engine.encode(frame, into: texture)
        let ok = await withCheckedContinuation { continuation in
            buffer.addCompletedHandler { continuation.resume(returning: $0.status == .completed) }
            buffer.commit()
        }
        XCTAssertTrue(ok)
        var result = [UInt32](repeating: 0, count: w * h)
        result.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        return result
    }

    @MainActor func testPageAndTransparentMargin() async throws {
        let document = try PDFMetalDocument(data: fixture(content))
        let rect = CGRect(x: 5, y: 7, width: 96, height: 80)
        let page = ScreenPage(number: 1, box: .mediaBox, rotation: 0, frame: rect,
                              visible: CGRect(origin: .zero, size: rect.size))
        let size = CGSize(width: 112, height: 92)
        let frame = try await ScreenFrame.render([page], size: size, document: document, previous: nil)
        let result = try await pixels(frame)
        for (i, pixel) in result.enumerated() {
            let x = i % 112, y = i / 112
            var expected: UInt32 = rect.contains(CGPoint(x: x, y: y)) ? 0xffffffff : 0
            if (37..<77).contains(y), (13..<93).contains(x) { expected = x < 53 ? 0xffff0000 : 0xff0000ff }
            guard pixel == expected else { return XCTFail("Mismatch at \(x), \(y)") }
        }
        let next = ScreenPage(number: 2, box: .mediaBox, rotation: 0, frame: rect, visible: page.visible)
        XCTAssertTrue(frame.preview([next], size: size).pages.isEmpty)
    }

    @MainActor func testPanAcrossTileBoundary() async throws {
        let document = try PDFMetalDocument(data: fixture(content))
        let size = CGSize(width: 640, height: 480)
        var previous: ScreenFrame?
        for left in [2000, 2100] {
            let page = ScreenPage(number: 1, box: .mediaBox, rotation: 0,
                frame: CGRect(x: -left, y: -1300, width: 4608, height: 3840),
                visible: CGRect(x: left, y: 1300, width: 640, height: 480))
            let frame = try await ScreenFrame.render([page], size: size, document: document, previous: previous)
            let tiles = try XCTUnwrap(frame.windows[1]).tiles
            if let old = previous?.windows[1] {
                XCTAssertTrue(tiles.contains { tile in old.tiles.contains { $0.texture === tile.texture } })
            }
            let result = try await pixels(frame)
            // PDF bottom-left coordinates, magnified 48x. The split is at x=48 and top at y=50.
            for (i, pixel) in result.enumerated() {
                let x = i % 640 + left, y = i / 640 + 1300
                let expected: UInt32 = y < 1440 ? 0xffffffff : (x < 2304 ? 0xffff0000 : 0xff0000ff)
                guard pixel == expected else { return XCTFail("Mismatch at \(x), \(y)") }
            }
            previous = frame
        }
    }

    @MainActor func testLiveEditsExcludeOnlyEditedPage() throws {
        let document = try XCTUnwrap(PDFDocument(data: fixture(content, second: content)))
        let page = try XCTUnwrap(document.page(at: 0))
        XCTAssertNotNil(page.screenSource(for: .mediaBox))
        page.addAnnotation(PDFAnnotation(bounds: CGRect(x: 8, y: 8, width: 12, height: 16), forType: .square))
        XCTAssertNil(page.screenSource(for: .mediaBox))
        XCTAssertNotNil(document.page(at: 1)?.screenSource(for: .mediaBox))
    }
}
