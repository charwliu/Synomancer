import Foundation
import Metal
import ImageIO
import GraphicsCore
import SVG
import SVGSystemRenderer
import SVGMVGRenderer
import XCTest
@testable import MVG

@MainActor
final class ComparisonTests: XCTestCase {
    private func scene(_ xml: String) throws -> SVGScene {
        let doc = try SVG.SVGDocument(data: Data(xml.utf8), source: "fixture.svg", limits: SVGLimits())
        return try doc.scene(text: SVGCoreTextProvider())
    }

    private func system(_ scene: SVGScene, _ w: Int, _ h: Int) throws -> [UInt8] {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        try SVGSystemRenderer.draw(scene, in: ctx)
        ctx.flush()
        return Array(UnsafeRawBufferPointer(start: ctx.data, count: w * h * 4))
    }

    private func compare(_ scene: SVGScene, label: String, tolerance: Double = 3) async throws -> [UInt8] {
        let w = Int(scene.bounds.size.width), h = Int(scene.bounds.size.height)
        let list = try SVGRecorder.record(scene)
        let renderer = try MVGRenderer()
        let canvas = PixelRect(x: 0, y: 0, width: w, height: h)
        let expected = try system(scene, w, h)
        var full: [UInt8] = []
        for region in [canvas, PixelRect(x: w/4, y: h/4, width: w/2, height: h/2)] {
            let options = RenderOptions(canvas: canvas, pageToPixels: .identity, region: region)
            let output = try await renderer.renderOutput(list, options: options)
            let texture = output.texture
            XCTAssertEqual(texture.pixelFormat, .rgba8Unorm)
            XCTAssertEqual(texture.width, region.width)
            XCTAssertEqual(texture.height, region.height)
            var bytes = [UInt8](repeating: 0, count: region.width * region.height * 4)
            bytes.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: region.width * 4,
                    from: MTLRegionMake2D(0, 0, region.width, region.height), mipmapLevel: 0)
            }
            var error = 0, mismatched = 0, tileError = 0
            for y in 0..<region.height {
                for x in 0..<region.width {
                    let i = 4 * (y * region.width + x)
                    let j = 4 * ((region.y + y) * w + region.x + x)
                    var peak = 0
                    for k in 0..<4 {
                        let d = abs(Int(bytes[i+k]) - Int(expected[j+k]))
                        peak = max(peak, d)
                        error += d
                        if !full.isEmpty { tileError += abs(Int(bytes[i+k]) - Int(full[j+k])) }
                    }
                    if peak > 32 { mismatched += 1 }
                }
            }
            let mean = Double(error) / Double(bytes.count)
            let fraction = Double(mismatched * 4) / Double(bytes.count)
            let seam = Double(tileError) / Double(bytes.count)
            print("SVG-Metal \(label) \(region) mean=\(mean) outliers=\(fraction) tileMean=\(seam)")
            XCTAssertLessThan(mean, tolerance)
            XCTAssertLessThan(fraction, 0.055)
            XCTAssertLessThan(seam, 0.5)
            if full.isEmpty { full = bytes }
        }
        return full
    }

    func testScene() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Scene", withExtension: "svg", subdirectory: "Fixtures"))
        let s = try scene(String(contentsOf: url, encoding: .utf8))
        let output = try await compare(s, label: "scene")
        XCTAssertGreaterThan(output[4 * (10 * 128 + 2)], 235)
        XCTAssertEqual(Double(output[4 * (70 * 128 + 40) + 2]), 128, accuracy: 2)
        XCTAssertEqual(output[4 * (50 * 128 + 5) + 3], 0)
    }

    func testPatternAndImage() async throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 8, width: 16, height: 8))
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let s = try scene("""
          <svg width="64" height="32">
            <defs><pattern id="p" width="16" height="16" patternUnits="userSpaceOnUse">
              <rect width="8" height="16" fill="blue"/>
            </pattern></defs>
            <rect width="32" height="32" fill="url(#p)"/>
            <image x="32" width="32" height="32" href="data:image/png;base64,\((data as Data).base64EncodedString())"/>
          </svg>
          """)
        let output = try await compare(s, label: "images")
        XCTAssertEqual(output[4 * (4 * 64 + 18) + 2], 255)
        XCTAssertEqual(output[4 * (4 * 64 + 40)], 255)
        XCTAssertEqual(output[4 * (24 * 64 + 40) + 3], 0)
    }

    func testTiger() async throws {
        let url = ProcessInfo.processInfo.environment["MVG_TIGER"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.module.url(forResource: "tiger", withExtension: "svg", subdirectory: "Fixtures")
        guard let url else { throw XCTSkip("Supply tiger.svg via MVG_TIGER or Fixtures") }
        let s = try scene(String(contentsOf: url, encoding: .utf8))
        let output = try await compare(s, label: "tiger")
        let i = 4 * (130 * 495 + 400)
        XCTAssertEqual(Array(output[i..<i+4]), [204,114,38,255])
    }

    func testMaskAndTextPath() async throws {
        let s = try scene("""
          <svg width="128" height="64">
            <defs>
              <mask id="m"><rect x="12" width="40" height="24" fill="red"/></mask>
              <path id="p" d="M8 53 Q64 28 120 53"/>
            </defs>
            <rect width="64" height="24" fill="blue" mask="url(#m)"/>
            <text font-size="18"><textPath href="#p">Metal</textPath></text>
          </svg>
          """)
        let output = try await compare(s, label: "mask-text")
        XCTAssertEqual(output[4 * (8 * 128 + 4) + 3], 0)
        XCTAssertEqual(Double(output[4 * (8 * 128 + 16) + 3]), 54, accuracy: 2)
        XCTAssertTrue(output.suffix(128 * 32 * 4).contains { $0 > 128 })
    }

    func testRejectExcessivePatternAndCompositeMask() throws {
        let pattern = try scene("""
          <svg width="64" height="64">
            <defs><pattern id="p" width="0.1" height="0.1" patternUnits="userSpaceOnUse">
              <rect width="1" height="1"/>
            </pattern></defs>
            <rect width="64" height="64" fill="url(#p)"/>
          </svg>
          """)
        XCTAssertThrowsError(try SVGRecorder.record(pattern)) {
            guard case MVGError.capacityExceeded = $0 else { return XCTFail("\($0)") }
        }
        let mask = try scene("""
          <svg width="64" height="64">
            <mask id="m"><rect width="40" height="24"/><circle r="5"/></mask>
            <rect width="64" height="64" mask="url(#m)"/>
          </svg>
          """)
        XCTAssertThrowsError(try SVGRecorder.record(mask)) {
            guard case MVGError.unsupportedFeature = $0 else { return XCTFail("\($0)") }
        }
    }

    func testColorGlyphSizesIndependentOfOrder() async throws {
        let small = "<text x='2' y='18' font-size='12'>😀</text>"
        let large = "<text x='34' y='57' font-size='56'>😀</text>"
        let renderer = try MVGRenderer()
        let canvas = PixelRect(x: 0, y: 0, width: 128, height: 80)
        let options = RenderOptions(canvas: canvas, pageToPixels: .identity, region: canvas)
        func render(_ body: String) async throws -> [UInt8] {
            let s = try scene("<svg width='128' height='80'>\(body)</svg>")
            let output = try await renderer.renderOutput(SVGRecorder.record(s), options: options)
            var bytes = [UInt8](repeating: 0, count: 128 * 80 * 4)
            bytes.withUnsafeMutableBytes {
                output.texture.getBytes($0.baseAddress!, bytesPerRow: 128 * 4,
                    from: MTLRegionMake2D(0, 0, 128, 80), mipmapLevel: 0)
            }
            return bytes
        }
        let a = try await render(small + large)
        let b = try await render(large + small)
        XCTAssertTrue(a.contains { $0 > 128 })
        XCTAssertTrue(a == b)
    }

    func testRejectDashedStroke() throws {
        let s = try scene("<svg width='32' height='32'><path d='M0 2 H20' stroke='red' stroke-dasharray='2 2'/></svg>")
        XCTAssertThrowsError(try SVGRecorder.record(s)) {
            guard case MVGError.unsupportedFeature = $0 else { return XCTFail("\($0)") }
        }
    }

    func testRejectUnsupportedGroup() throws {
        let s = try scene("""
            <svg width="32" height="32">
              <filter id="b"><feGaussianBlur stdDeviation="2"/></filter>
              <rect width="32" height="32"/><rect width="8" height="8" filter="url(#b)"/>
            </svg>
            """)
        XCTAssertThrowsError(try SVGRecorder.record(s)) {
            guard case MVGError.unsupportedFeature = $0 else { return XCTFail("\($0)") }
        }
    }
}
