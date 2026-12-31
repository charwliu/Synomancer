import MVGCG
import struct GraphicsCore.Size2D
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import GraphicsCoreHB
import struct GraphicsCore.ResourceTable
import Foundation
import ImageIO
import Metal
import XCTest
@testable import MVG

private let rect = Rect2D(x: 0, y: 0, width: 192, height: 144)
private let surface = PixelRect(x: 0, y: 0, width: 192, height: 144)
private let red = RGBA(1, 0, 0), green = RGBA(0, 1, 0), blue = RGBA(0, 0, 1)
private let ramp = Gradient([.init(0, red), .init(1, blue)])

private struct Pixels {
    let bytes: [UInt8]
    let width: Int
    subscript(_ x: Int, _ y: Int) -> SIMD4<Int> {
        let i = (y * width + x) * 4
        return SIMD4(Int(bytes[i]), Int(bytes[i+1]), Int(bytes[i+2]), Int(bytes[i+3]))
    }
}

private func render(_ list: DisplayList, tile: PixelRect? = nil, save: Bool = false,
                    aa: CoverageSampling = .area) async throws -> Pixels {
    let renderer = try MVGRenderer()
    let options = RenderOptions(canvas: surface, pageToPixels: .identity, region: tile ?? surface, antialiasing: aa)
    let output = try await renderer.renderOutput(list, options: options, indexed: tile != nil)
    let texture = output.texture
    if save, let path = ProcessInfo.processInfo.environment["MVG_CSS_OUTPUT"] {
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                                 "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try VectorRenderer.snapshot(texture), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
    var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
    bytes.withUnsafeMutableBytes {
        texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    }
    return Pixels(bytes: bytes, width: texture.width)
}

final class CSSDrawingTests: XCTestCase, @unchecked Sendable {
    func testBackgroundOrderClipsAndRepeat() async throws {
        let r = try MVGRecorder(bounds: rect, resources: testResources())
        let box = CSSBox(bounds: rect, corners: .init(40), borders: .init(.init(width: 8, color: .clear)),
                         padding: .init(12), color: green, backgrounds: [
            .init(.image(photo), origin: .content, clip: .content, size: Size2D(width: 12, height: 12),
                  position: .init(0.5, 0.5), repetition: .x),
            .init(.gradient(.linear(ramp, angle: .pi / 2)), clip: .padding,
                  size: Size2D(width: 40, height: 22), repetition: .none)
        ])
        try r.drawCSSBackground(box)
        let p = try await render(r.finish())
        XCTAssertEqual(p[10,10].w, 0)
        XCTAssertEqual(p[96,4].w, 0)
        XCTAssertEqual(p[96,10].y, 255)
        XCTAssertGreaterThan(p[45,23].z, 210)
        XCTAssertEqual(p[15,72].y, 255)
        XCTAssertEqual(p[22,72].x, 255)
        XCTAssertEqual(p[100,72].x, 255)
        XCTAssertEqual(p[100,90].y, 255)
    }

    func testCSSAnglesEllipseAndPremultipliedStops() async throws {
        let r = try MVGRecorder(bounds: rect, resources: testResources())
        let fade = Gradient([.init(0, red), .init(1, .clear)])
        let gradients: [CSSGradient] = [.linear(fade, angle: .pi / 2),
                                        .radial(ramp, radii: .init(width: 40, height: 20)),
                                        .conic(ramp), .linear(ramp, angle: 0)]
        for (index, gradient) in gradients.enumerated() {
            let cell = Rect2D(x: Double(index % 2 * 96), y: Double(index / 2 * 72), width: 96, height: 72)
            try r.drawCSSBox(.init(bounds: cell, backgrounds: [.init(.gradient(gradient))]))
        }
        let p = try await render(r.finish())
        XCTAssertEqual(p[48,36].w, 128, accuracy: 4)
        XCTAssertEqual(p[48,36].x, p[48,36].w, accuracy: 2)
        XCTAssertGreaterThan(p[144,36].x, 230)
        XCTAssertEqual(p[164,36].x, p[144,46].x, accuracy: 9)
        XCTAssertLessThan(p[144,60].x, 5)
        XCTAssertEqual(p[76,108].z, 64, accuracy: 4)
        XCTAssertEqual(p[48,132].z, 128, accuracy: 4)
        XCTAssertEqual(p[20,108].z, 191, accuracy: 4)
        XCTAssertGreaterThan(p[140,76].z, 225)
        XCTAssertGreaterThan(p[140,140].x, 225)
    }

    func testBordersAndBoxRadii() async throws {
        let r = try MVGRecorder(bounds: rect, resources: testResources())
        let sides = CSSEdges<CSSBorder>(top: .init(width: 9, style: .double, color: red),
                                         right: .init(width: 6, color: blue),
                                         bottom: .init(width: 5, color: green),
                                         left: .init(width: 11, color: .white))
        try r.drawCSSBorder(.init(bounds: rect, corners: .init(24), borders: sides))
        let p = try await render(r.finish())
        XCTAssertEqual(p[1,1].w, 0)
        XCTAssertEqual(p[96,1].x, 255)
        XCTAssertEqual(p[96,4].w, 0)
        XCTAssertEqual(p[96,7].x, 255)
        XCTAssertEqual(p[189,72].z, 255)
        XCTAssertEqual(p[96,142].y, 255)
        XCTAssertEqual(p[9,72].y, 255)
        XCTAssertEqual(p[12,72].w, 0)
    }

    func testTableAndDecorationsMatchTile() async throws {
        let r = try MVGRecorder(bounds: rect, resources: testResources())
        let styles: [CSSBorder.Style] = [.solid, .double, .dashed, .dotted, .inset, .outset, .ridge, .groove]
        for (index, style) in styles.enumerated() {
            let cell = Rect2D(x: Double(2 + index % 4 * 48), y: Double(2 + index / 4 * 42), width: 44, height: 38)
            let edge = CSSBorder(width: 5, style: style, color: .init(0.2, 0.4, 0.8))
            let box = CSSBox(bounds: cell, corners: .init(8), borders: .init(edge),
                             backgrounds: [.init(.gradient(.linear(ramp, angle: .pi / 2)), clip: .padding)])
            try r.drawCSSBackground(box)
            try r.drawCSSBorder(box)
        }
        let lines: [CSSTextDecoration.Style] = [.solid, .double, .dotted, .dashed, .wavy]
        for (index, style) in lines.enumerated() {
            try r.drawCSSTextDecoration(.init(start: .init(4, 90), end: .init(176, 90),
                                              offset: Double(index * 12), thickness: 2, style: style, color: green))
        }
        try r.drawCSSTextDecoration(.init(start: .init(186, 86), end: .init(186, 143),
                                          offset: 1, thickness: 2, style: .double, color: red))
        let list = try r.finish()
        let full = try await render(list, save: true)
        XCTAssertEqual(full[183,104].x, 255)
        for i in 0..<5 {
            let count = (4..<176).filter { full[$0, 90 + i * 12].w > 0 }.count
            if i == 1 { XCTAssertEqual(count, 0) }
            else { XCTAssertGreaterThan(count, 10) }
        }
        let tile = try await render(list, tile: .init(x: 29, y: 8, width: 147, height: 135))
        var peak = 0
        for i in tile.bytes.indices {
            let index = ((i / 588 + 8) * 192 + 29) * 4 + i % 588
            let diff = abs(Int(tile.bytes[i]) - Int(full.bytes[index]))

            peak = max(peak, diff)
        }
        print("CSS table tile max channel difference", peak)
        XCTAssertLessThanOrEqual(peak, 1)
    }

    func testFixedPageTableWithHarfBuzzAndSelection() async throws {
        let fonts = try HBSystemFonts.shared.fonts(for: "Table表格Cell 12", families: ["Helvetica"])
        let resources = try ResourceTable(scope: fonts.scope, images: [], fonts: fonts, maxImageBytes: 0)
        let r = try MVGRecorder(bounds: rect, resources: resources)
        let border = CSSBorder(width: 2, color: blue)
        let hidden = CSSBorder(width: 0, style: .hidden, color: .clear)
        for i in 0..<4 {
            let cell = Rect2D(x: Double((i % 2) * 96), y: Double((i / 2) * 72), width: 96, height: 72)
            let sides = CSSEdges(top: i < 2 ? border : hidden, right: border, bottom: border,
                                 left: i % 2 == 0 ? border : hidden)
            try r.drawCSSBox(.init(bounds: cell, borders: sides, color: .white))
        }
        try r.fill(Rect2D(x: 8, y: 16, width: 72, height: 28).mvgPath, paint: .solid(green), rule: .nonZero)
        for (i, string) in ["Table", "表格", "Cell 1", "Cell 2"].enumerated() {
            let x = Double(i % 2 * 96 + 12), y = Double(i / 2 * 72 + 36)
            // Shaping can instantiate a variable fallback face absent from the base catalog.
            let blob = try hbText(string, size: 15, fonts: fonts)
            let lease = try ResourceTable(scope: fonts.scope, images: [], fonts: blob.fonts, maxImageBytes: 0)
            let cell = try MVGRecorder(bounds: rect, resources: lease)
            try cell.concat(.init(translationX: x, y: y))
            try cell.draw(text: blob, paint: .init(fill: .solid(.init(0, 0, 0))))
            try r.draw(list: cell.finish(), transform: .identity, opacity: 1)
            try r.drawCSSTextDecoration(.init(start: .init(x, y), end: .init(x + 64, y),
                                               offset: 5, thickness: 2, color: red))
        }
        let list = try r.finish()
        let p = try await render(list)
        XCTAssertEqual(p[95,50], .init(0, 0, 255, 255))
        XCTAssertEqual(p[96,50], .init(repeating: 255))
        XCTAssertEqual(p[70,22], .init(0, 255, 0, 255))
        XCTAssertEqual(p[70,41], .init(255, 0, 0, 255))
        XCTAssertTrue((23..<36).contains { y in (12..<60).contains { x in p[x,y].y < 50 } })
        XCTAssertTrue((18..<36).contains { y in (108..<154).contains { x in p[x,y].x < 50 } })
    }

    func testFractionalVerticalEdges() async throws {
        let r = try MVGRecorder(bounds: rect, resources: testResources())
        try r.fill(Rect2D(x: 50, y: 2, width: 5.0 / 3, height: 40).mvgPath,
                   paint: .solid(.white), rule: .nonZero)
        let list = try r.finish()
        for x in [0, 13, 29, 49] {
            let p = try await render(list, tile: .init(x: x, y: 0, width: 80, height: 64))
            XCTAssertEqual(p[51 - x, 16].w, 170, accuracy: 1)
        }
    }

    func testTinyRepeatedImageAndGradientPeriod() async throws {
        let r = try MVGRecorder(bounds: rect, resources: testResources())
        let pattern = CSSBackground(.image(photo), size: Size2D(width: 1.5, height: 1.5),
                                    offset: .init(0.5, -0.5))
        try r.drawCSSBox(.init(bounds: rect, backgrounds: [pattern]))
        let repeating = Gradient([.init(0, green), .init(1, blue)], extend: .repeatPattern)
        let top = CSSBackground(.gradient(.linear(repeating, angle: .pi / 2, span: 0.25)))
        try r.drawCSSBox(.init(bounds: Rect2D(x: 0, y: 0, width: 192, height: 48), backgrounds: [top]))
        let list = try r.finish()
        XCTAssertLessThanOrEqual(list.commandCount, 6)
        for aa in CoverageSampling.allCases {
            let p = try await render(list, aa: aa)
            XCTAssertGreaterThan(p[3,20].y, 220)
            XCTAssertGreaterThan(p[45,20].z, 220)
            XCTAssertEqual(p[3,20].y, p[51,20].y, accuracy: 1)
            for y in 49..<144 {
                for x in 0..<192 where p[x,y].w != 255 || p[x,y].x != 255 {
                    return XCTFail("Unexpected image seam at \(x), \(y) in \(aa)")
                }
            }
        }
    }

    func testRepeatedLinearGradientHasNoFractionalSeams() async throws {
        for angle in [0.0, Double.pi / 2, Double.pi, -Double.pi / 2] {
            let r = try MVGRecorder(bounds: rect, resources: testResources())
            let layer = CSSBackground(.gradient(.linear(ramp, angle: angle)),
                                      size: .init(width: 12, height: 9), offset: .init(0.5, 0.5))
            try r.drawCSSBackground(.init(bounds: rect, backgrounds: [layer]))
            let list = try r.finish()
            let p = try await render(list)
            XCTAssertEqual(stride(from: 3, to: p.bytes.count, by: 4).map { p.bytes[$0] }.min(), 255)
            XCTAssertEqual(p[3, 2], p[15, 11])
        }
    }

    func testRepeatedGradientPeriodBoundariesMatchTile() async throws {
        let r = try MVGRecorder(bounds: rect, resources: testResources())
        // Place the exact repeat boundary at the pixel center.
        let layer = CSSBackground(.gradient(.linear(ramp, angle: .pi / 2)),
                                  size: .init(width: 34, height: 40), offset: .init(0.5, 0))
        try r.drawCSSBox(.init(bounds: rect, backgrounds: [layer]))
        let list = try r.finish()
        let page = try await render(list)
        let tile = try await render(list, tile: .init(x: 29, y: 8, width: 147, height: 100))
        for x in [34, 68, 102, 136, 170] {
            XCTAssertEqual(page[x, 40].x, 255)
            XCTAssertEqual(tile[x - 29, 32], page[x, 40])
        }
    }

    func testRepeatedCSSHardStopsKeepAlphaAndPhase() async throws {
        let r = try MVGRecorder(bounds: rect, resources: testResources())
        let pulse = Gradient([.init(0.25, .clear), .init(0.25, red), .init(0.2501, red), .init(0.2501, .clear)])
        let layer = CSSBackground(.gradient(.linear(pulse, angle: .pi / 2)),
                                  size: .init(width: 64, height: 40), offset: .init(0.5, 0))
        try r.drawCSSBox(.init(bounds: rect, backgrounds: [layer]))
        let list = try r.finish()
        let page = try await render(list)
        let tile = try await render(list, tile: .init(x: 9, y: 4, width: 160, height: 40))
        for x in [16, 80, 144] {
            XCTAssertEqual(page[x - 1, 20].w, 0)
            XCTAssertEqual(page[x, 20], .init(255, 0, 0, 255))
            XCTAssertEqual(page[x + 1, 20].w, 0)
            XCTAssertEqual(page[x, 20], tile[x - 9, 16])
        }
    }

    func testCompoundFailureIsAtomic() throws {
        let r = try MVGRecorder(bounds: rect, resources: testResources())
        try r.concat(.init(translationX: 1, y: 2))
        let before = r.transform
        let box = CSSBox(bounds: rect, color: red, backgrounds: [
            .init(.gradient(.linear(ramp, angle: .nan))), .init(.image(photo))
        ])
        XCTAssertThrowsError(try r.drawCSSBox(box))
        XCTAssertThrowsError(try r.drawCSSBox(.init(bounds: rect, color: red, backgrounds: [
            .init(.gradient(.linear(ramp, angle: 0)), size: .init(width: 0.0001, height: 1))
        ])))
        XCTAssertThrowsError(try r.drawCSSTextDecoration(.init(start: .zero, end: .init(100, 0),
            offset: 0, thickness: 1e-12, style: .wavy, color: blue)))
        XCTAssertEqual(r.transform, before)
        XCTAssertEqual(try r.finish().commandCount, 0)
    }
}
