import Metal
import XCTest

@testable import MVG

final class RenderingTests: XCTestCase {
    func pixel(_ image: MTLTexture, _ x: Int, _ y: Int) -> UInt32 {
        var value: UInt32 = 0
        image.getBytes(&value, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return value
    }

    func testRectangle() throws {
        let renderer = try VectorRenderer()
        var scene = Scene(background: .white)
        scene.fill(.rect(10, 10, 30, 20), with: .solid(RGBA(1, 0, 0)))
        let image = try renderer.render(scene, width: 73, height: 49)
        XCTAssertEqual(pixel(image, 20, 20), 0xff00_00ff)
        XCTAssertEqual(pixel(image, 60, 30), 0xffff_ffff)
    }
}

extension RenderingTests {
    func testGeometryAndReuse() throws {
        let renderer = try VectorRenderer()
        var scene = Scene()
        var donut = VectorPath.rect(0, 0, 48, 48)
        donut.append(.ellipse(center: Point(24, 24), radii: Point(10, 10)))
        scene.fill(donut, with: .solid(.white), rule: .evenOdd, transform: .translation(8, 8))
        var path = VectorPath()
        path.move(to: Point(10, 70))
        path.line(to: Point(40, 70))
        path.quad(to: Point(60, 70), control: Point(50, 90))
        scene.stroke(path, with: .solid(RGBA(1, 0, 0)), style: Stroke(width: 6, cap: .round))
        let image = try renderer.render(scene, width: 75, height: 90)
        XCTAssertEqual(pixel(image, 3, 4), 0)
        XCTAssertEqual(pixel(image, 10, 10), 0xffff_ffff)
        XCTAssertEqual(pixel(image, 32, 32), 0)
        XCTAssertEqual(pixel(image, 9, 70), 0xff00_00ff)
        XCTAssertEqual(pixel(image, 20, 70), 0xff00_00ff)
        XCTAssertEqual(pixel(image, 50, 80), 0xff00_00ff)
        let bytes = renderer.scratchBytes
        let blank = try renderer.render(Scene(), width: 75, height: 90)
        XCTAssertEqual(pixel(blank, 20, 70), 0)
        XCTAssertEqual(pixel(image, 20, 70), 0xff00_00ff)
        XCTAssertEqual(renderer.scratchBytes, bytes)
        renderer.releaseResources()
        XCTAssertEqual(renderer.scratchBytes, 0)
    }

    func testClip() throws {
        var scene = Scene()
        scene.beginClip(.rect(5, 5, 50, 50))
        scene.beginClip(.rect(20, 20, 70, 70))
        scene.fill(.rect(0, 0, 96, 96), with: .solid(.white))
        scene.endClip()
        scene.endClip()
        scene.fill(.rect(75, 75, 10, 10), with: .solid(RGBA(0, 1, 0)))
        let image = try VectorRenderer().render(scene, width: 96, height: 96)
        XCTAssertEqual(pixel(image, 10, 10), 0)
        XCTAssertEqual(pixel(image, 32, 32), 0xffff_ffff)
        XCTAssertEqual(pixel(image, 60, 60), 0)
        XCTAssertEqual(pixel(image, 80, 80), 0xff00_ff00)
    }

    func testGradientsAndImages() throws {
        let renderer = try VectorRenderer()
        let source = try renderer.render(Scene(background: RGBA(0, 0, 1)), width: 32, height: 32)
        let g = Gradient([.init(0, .white), .init(1, .black)])
        var scene = Scene()
        scene.fill(.rect(0, 0, 64, 32), with: .linear(g, from: .zero, to: Point(64, 0)))
        scene.fill(.rect(0, 32, 64, 64), with: .radial(g, center: Point(32, 64), radius: 30))
        scene.fill(.rect(64, 0, 32, 32), with: .image(0))
        scene.fill(
            .rect(64, 32, 64, 64),
            with: .sweep(g, center: Point(96, 64), startRadians: 0, endRadians: 2 * .pi))
        let texture = try renderer.render(scene, width: 128, height: 96, images: [source])
        XCTAssertGreaterThan(pixel(texture, 4, 4) & 255, 220)
        XCTAssertLessThan(pixel(texture, 60, 4) & 255, 30)
        XCTAssertGreaterThan(pixel(texture, 32, 64) & 255, 220)
        XCTAssertLessThan(pixel(texture, 2, 64) & 255, 30)
        XCTAssertEqual(pixel(texture, 70, 8), 0xffff_0000)
        XCTAssertGreaterThan(pixel(texture, 112, 65) & 255, 220)
        XCTAssertLessThan(pixel(texture, 112, 62) & 255, 30)
    }

    func testLinearLightGradientEncodesAfterAlphaInterpolation() throws {
        let renderer = try VectorRenderer()
        var scene = Scene()
        for row in 0..<2 {
            var gradient = Gradient([.init(0, RGBA(1, 0, 0, 0.25)), .init(1, RGBA(0, 0, 1, 0.75))])
            gradient.interpolation = .linearSRGB
            gradient.alphaInterpolation = row == 0 ? .straight : .premultiplied
            scene.fill(.rect(0, Float(row * 8), 64, 8),
                       with: .linear(gradient, from: Point(0, 0), to: Point(64, 0)))
        }
        let texture = try renderer.render(scene, width: 64, height: 16)
        for x in 0..<64 {
            let t = (Double(x) + 0.5) / 64
            let alpha = 0.25 + 0.5 * t
            func channel(_ v: Double) -> UInt32 {
                let encoded = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
                return UInt32((encoded * alpha * 255).rounded())
            }
            for row in 0..<2 {
                let blue = row == 0 ? t : 0.75 * t / alpha
                let expected = UInt32((alpha * 255).rounded()) << 24 | channel(blue) << 16 | channel(1 - blue)
                XCTAssertEqual(pixel(texture, x, row * 8 + 4), expected, "x=\(x) row=\(row)")
            }
        }
    }

    func testStraightSRGBGradientPremultipliesAfterSampling() throws {
        var scene = Scene()
        for row in 0..<2 {
            let clearRed = RGBA(1, 0, 0, 0)
            let blue = RGBA(0, 0, 1, 1)
            var gradient = row == 0
                ? Gradient([.init(0, clearRed), .init(1, blue)])
                : Gradient([.init(0, clearRed), .init(0.5, blue), .init(1, clearRed)])
            gradient.alphaInterpolation = .straight
            scene.fill(.rect(0, Float(row * 8), 128, 8),
                       with: .linear(gradient, from: .zero, to: Point(128, 0)))
        }
        let encoding = try Encoding(scene, images: [])
        XCTAssertEqual(encoding.knots.count, 2 + 5 * 5)
        let texture = try VectorRenderer().render(scene, width: 128, height: 16)
        for row in 0..<2 {
            for x in 0..<128 {
                let t = (Double(x) + 0.5) / 128
                let a = row == 0 ? t : 1 - abs(2 * t - 1)
                let alpha = UInt32((255 * a).rounded())
                let red = UInt32((255 * a * (1 - a)).rounded())
                let blue = UInt32((255 * a * a).rounded())
                XCTAssertEqual(pixel(texture, x, row * 8 + 4), alpha << 24 | blue << 16 | red, "row=\(row) x=\(x)")
            }
        }
    }

    func testLinearGradientAtDistantDeviceOrigin() throws {
        // At the middle pixel, the narrow transition is exactly 2/3 complete.
        let clear = RGBA(1, 1, 1, 0)
        let gradient = Gradient([.init(0, clear), .init(0.499, clear),
                                 .init(0.5005, .white), .init(1, .white)])
        let renderer = try VectorRenderer()
        for vertical in [false, true] {
            var scene = Scene()
            for d: Float in [0, 8131] {
                scene.fill(.rect(0, 0, 21, 21),
                           with: .linear(gradient, from: .zero, to: vertical ? Point(0, 21) : Point(21, 0)),
                           transform: .translation(vertical ? 0 : d, vertical ? d : 0))
            }
            let image = try renderer.render(scene, width: vertical ? 21 : 8152, height: vertical ? 8152 : 21)
            for i in 0..<21 {
                let expected: UInt32 = i < 10 ? 0 : (i == 10 ? 0xaaaa_aaaa : 0xffff_ffff)
                for d in [0, 8131] {
                    XCTAssertEqual(pixel(image, vertical ? 10 : i+d, vertical ? i+d : 10), expected)
                }
            }
        }
    }

    func testConcentricGradientAtDistantDeviceOrigin() throws {
        let gradient = Gradient([.init(0, .black), .init(1, .white)])
        var scene = Scene()
        #if os(macOS)
        let offset = 8192
        #else
        // Leave room for the whole second disk on 8192-wide simulator textures.
        let offset = 8160
        #endif
        for dx: Float in [0, Float(offset)] {
            scene.fill(.rect(0, 0, 32, 32),
                       with: .radial(gradient, center: Point(16, 16), radius: 15),
                       transform: .translation(dx, 0))
        }
        let image = try VectorRenderer().render(scene, width: offset + 32, height: 32)
        for y in 0..<32 {
            for x in 0..<32 {
                let t = min(1, hypot(Double(x) - 15.5, Double(y) - 15.5) / 15)
                let gray = UInt32((255 * t).rounded())
                let expected = 0xff00_0000 | gray * 0x010101
                for dx in [0, offset] {
                    XCTAssertEqual(pixel(image, x + dx, y), expected, "x=\(x + dx) y=\(y)")
                }
            }
        }
    }

    func testRadialFocusSurvivesLargeLocalOrigin() throws {
        // Half a Float ULP at 65536 disappears when added to the center.
        let f = 1.0 / 4096
        var gradient = Gradient([.init(0, .black), .init(1, .white)])
        gradient.focalOffset = SIMD2(f, 0)
        let renderer = try VectorRenderer()
        for center: Float in [16, 65536] {
            var scene = Scene()
            scene.fill(.rect(center - 16, 0, 32, 32),
                       with: .radial(gradient, center: Point(center, 16), radius: 16),
                       transform: .translation(16 - center, 0))
            let texture = try renderer.render(scene, width: 32, height: 32)
            for y in 0..<32 {
                for x in 0..<32 {
                    let u = (Double(x) - 15.5) / 16 - f
                    let v = (Double(y) - 15.5) / 16
                    let a = 1 - f * f
                    let t = (sqrt(u * u + a * v * v) + f * u) / a
                    let gray = UInt32((min(1, t) * 255).rounded())
                    XCTAssertEqual(pixel(texture, x, y), 0xff00_0000 | gray * 0x010101, "center=\(center) (\(x),\(y))")
                }
            }
        }
    }

    func testRadialAndLinearPaletteReuseInBothOrders() throws {
        let gradient = Gradient([.init(0, .black), .init(1, .white)])
        let radial = Paint.radial(gradient, center: Point(0, 0), radius: 64)
        let linear = Paint.linear(gradient, from: .zero, to: Point(64, 0))
        let renderer = try VectorRenderer()
        for radialFirst in [true, false] {
            var scene = Scene()
            for y in [0, 4, 8, 12] {
                let useRadial = y.isMultiple(of: 8) == radialFirst
                scene.fill(.rect(0, Float(y), 64, 4), with: useRadial ? radial : linear)
            }
            let encoding = try Encoding(scene, images: [])
            XCTAssertEqual(encoding.rampRows, 0)
            XCTAssertEqual(encoding.knots.count, 5)
            let image = try renderer.render(scene, width: 64, height: 16)
            for y in 0..<16 {
                let useRadial = (y / 4).isMultiple(of: 2) == radialFirst
                for x in 0..<64 {
                    let distance = useRadial ? hypot(Double(x) + 0.5, Double(y) + 0.5) : Double(x) + 0.5
                    let t = min(1, distance / 64)
                    let gray = UInt32((255 * t).rounded())
                    XCTAssertEqual(pixel(image, x, y), 0xff00_0000 | gray * 0x010101)
                }
            }
        }
    }

    func testMixedRampStorageAndTwoDimensionalHardEdges() throws {
        let renderer = try VectorRenderer()
        let ring = Gradient([.init(0.25, .black), .init(0.25, .white),
                             .init(0.2501, .white), .init(0.2501, .black)])
        let sector = Gradient([.init(0.2499, .black), .init(0.2499, .white),
                               .init(0.2501, .white), .init(0.2501, .black)])
        // A non-byte endpoint keeps the sampled palette in this mixed storage test.
        let smooth = Gradient([.init(0, RGBA(0.99, 1, 1)), .init(1, .black)])
        var scene = Scene()
        scene.fill(.rect(0, 0, 32, 32), with: .radial(ring, center: Point(8.5, 8.5), radius: 32))
        scene.fill(.rect(32, 0, 32, 32), with: .linear(smooth, from: Point(32, 0), to: Point(64, 0)))
        scene.fill(.rect(64, 0, 32, 32), with: .sweep(sector, center: Point(80.5, 8.5),
                                                     startRadians: 0, endRadians: 2 * .pi))
        scene.fill(.rect(96, 0, 32, 32), with: .radial(ring, center: Point(104.5, 8.5), radius: 32))
        let encoding = try Encoding(scene, images: [])
        XCTAssertEqual(encoding.rampRows, 1)
        XCTAssertEqual(encoding.knots.count, 2 * (1 + 4 * 2))
        let texture = try renderer.render(scene, width: 128, height: 32)
        for (x, y) in [(16, 8), (80, 16), (112, 8)] {
            XCTAssertEqual(pixel(texture, x - 1, y), 0xff00_0000)
            XCTAssertEqual(pixel(texture, x, y), 0xffff_ffff)
            XCTAssertEqual(pixel(texture, x + 1, y), 0xff00_0000)
        }
        XCTAssertGreaterThan(pixel(texture, 33, 8) & 255, 230)
        XCTAssertLessThan(pixel(texture, 62, 8) & 255, 25)
    }

    func testManyPathsAndBoundaries() throws {
        var scene = Scene()
        for y in 0..<20 {
            for x in 0..<30 {
                scene.fill(
                    .rect(Float(x * 12), Float(y * 18), 10, 10),
                    with: .solid((x + y) % 2 == 0 ? .white : .black))
            }
        }
        let texture = try VectorRenderer().render(scene, width: 361, height: 361)
        for y in 0..<20 {
            for x in 0..<30 {
                XCTAssertEqual(
                    pixel(texture, x * 12 + 2, y * 18 + 2), (x + y) % 2 == 0 ? 0xffff_ffff : 0xff00_0000)
                XCTAssertEqual(pixel(texture, x * 12 + 11, y * 18 + 2), 0)
            }
        }
    }

    func testRejectInvalidInput() throws {
        let renderer = try VectorRenderer()
        XCTAssertThrowsError(try renderer.render(Scene(), width: 0, height: 16))
        XCTAssertThrowsError(try renderer.render(Scene(), width: 8192, height: 8192))
        var scene = Scene()
        scene.endClip()
        XCTAssertThrowsError(try renderer.render(scene, width: 64, height: 64))
        scene = Scene()
        scene.fill(.rect(0, 0, 32, 32), with: .image(0))
        XCTAssertThrowsError(try renderer.render(scene, width: 64, height: 64))
    }
}

extension RenderingTests {
    func testDenseMapScratchBudget() throws {
        var encoding = try Encoding(Scene(), images: [])
        // Reproduce the point stream size without depending on the external map.
        encoding.points = Array(repeating: 0, count: 2_262_896)
        let arena = try Arena(encoding, width: 1096, height: 1060, background: .clear)
        XCTAssertLessThanOrEqual(arena.length, 256 << 20)
        XCTAssertGreaterThanOrEqual(Int(arena.config[21]), encoding.points.count)
        XCTAssertThrowsError(try Arena(encoding, width: 1096, height: 1060, background: .clear, growth: 4))
    }

    func testTileGrowth() throws {
        var scene = Scene()
        for _ in 0..<50 { scene.fill(.rect(0, 0, 256, 256), with: .solid(.white)) }
        let initial = try Arena(Encoding(scene, images: []), width: 256, height: 256, background: .clear)
        let renderer = try VectorRenderer()
        let image = try renderer.render(scene, width: 256, height: 256)
        XCTAssertGreaterThan(renderer.scratchBytes, initial.length)
        XCTAssertEqual(pixel(image, 128, 128), 0xffff_ffff)
        let blank = try renderer.render(Scene(), width: 17, height: 17)
        XCTAssertEqual(pixel(blank, 16, 16), 0)
    }

    func testMultipleClipGroups() throws {
        var scene = Scene()
        for i in 0..<140 {
            scene.beginClip(.rect(Float(i) * 2, 0, 1, 4))
            scene.fill(.rect(0, 0, 280, 4), with: .solid(.white))
            scene.endClip()
        }
        let image = try VectorRenderer().render(scene, width: 280, height: 4)
        for x in 0..<280 { XCTAssertEqual(pixel(image, x, 2), x % 2 == 0 ? 0xffff_ffff : 0) }
    }

    func testLargePathScan() throws {
        var scene = Scene()
        for i in 0..<53000 {
            scene.fill(.rect(Float(i % 256) * 2, Float(i / 256) * 2, 1, 1), with: .solid(.white))
        }
        XCTAssertGreaterThan(try Encoding(scene, images: []).tags.count, 256 * 1024)
        let image = try VectorRenderer().render(scene, width: 512, height: 416)
        for i in [0, 32767, 52429, 52999] {
            XCTAssertEqual(pixel(image, i % 256 * 2, i / 256 * 2), 0xffff_ffff)
            XCTAssertEqual(pixel(image, i % 256 * 2 + 1, i / 256 * 2), 0)
        }
    }
}

extension RenderingTests {
    func testBlurAndGroupOpacity() throws {
        var scene = Scene()
        scene.blurredRect(
            center: Point(30, 30), size: Point(32, 32), radius: 4, standardDeviation: 3, color: .white)
        scene.beginClip(.rect(60, 0, 30, 60), opacity: 0.5)
        scene.fill(.rect(60, 0, 60, 60), with: .solid(.white))
        scene.endClip()
        let image = try VectorRenderer().render(scene, width: 120, height: 60)
        XCTAssertEqual(pixel(image, 30, 30), 0xffff_ffff)
        XCTAssertEqual(pixel(image, 0, 30), 0)
        XCTAssertTrue((50...200).contains(pixel(image, 46, 30) >> 24))
        XCTAssertTrue((127...128).contains(pixel(image, 70, 30) >> 24))
        XCTAssertEqual(pixel(image, 110, 30), 0)
    }
}

extension RenderingTests {
    func testStreamBudgetStopsBeforeInvalidTail() throws {
        // The unmatched clip distinguishes early rejection from a final size check.
        var scene = Scene()
        let box = VectorPath.rect(0, 0, 1, 1)
        for i in 0..<1024 {
            let color = RGBA((Float(i) + 0.5) / 1024, 0, 0)
            let gradient = Gradient([.init(0, color), .init(1, .white)])
            scene.fill(box, with: .linear(gradient, from: .zero, to: Point(1, 0)))
        }
        for wide in [false, true] {
            let encoding = try Encoding(scene, images: [], wide: wide)
            XCTAssertEqual(encoding.rampRows, 1024)
            // Allocator rounding varies between invocations. Only the payload
            // is a deterministic lower bound for a fresh encoding.
            let payload = 1024 * 512 * encoding.rampStride
            let limit = payload * 2
            let bounded = try Encoding(scene, images: [], wide: wide, byteLimit: limit)
            XCTAssertEqual(bounded.ramps, encoding.ramps)
            XCTAssertLessThanOrEqual(bounded.storageBytes, limit)
            XCTAssertThrowsError(try Encoding(scene, images: [], wide: wide, byteLimit: payload - 1)) {
                XCTAssertEqual($0 as? VectorError, .capacityExceeded)
            }
            var invalid = scene
            invalid.endClip()
            XCTAssertThrowsError(try Encoding(invalid, images: [], wide: wide, byteLimit: 64 << 10)) {
                XCTAssertEqual($0 as? VectorError, .capacityExceeded)
            }
        }
    }

    func testBudgetForExpandedKnotsAndLongContour() throws {
        let gradient = Gradient([.init(0, .clear), .init(0.5, .white), .init(1, .clear)])
        var scene = Scene()
        scene.fill(.rect(0, 0, 32, 32), with: .linear(gradient, from: .zero, to: Point(32, 0)))
        let compact = try Encoding(scene, images: [], byteLimit: 2048)
        XCTAssertEqual(compact.knots.count, 16)
        XCTAssertThrowsError(try Encoding(scene, images: [], byteLimit: compact.knots.count * 4 - 1)) {
            XCTAssertEqual($0 as? VectorError, .capacityExceeded)
        }
        // Wide output still expands the sRGB stops into linear working space.
        XCTAssertThrowsError(try Encoding(scene, images: [], wide: true, byteLimit: 2048)) {
            XCTAssertEqual($0 as? VectorError, .capacityExceeded)
        }
        var path = VectorPath()
        path.move(to: .zero)
        for i in 1...100_000 { path.line(to: Point(Float(i), Float(i % 7))) }
        var lines = Scene()
        lines.fill(path, with: .solid(.black))
        let stream = try Encoding(lines, images: [])
        XCTAssertEqual(stream.points.count, 200_004)
        path.line(to: Point(.nan, 0))
        lines.fill(path, with: .solid(.white))
        XCTAssertThrowsError(try Encoding(lines, images: [], byteLimit: 512 << 10)) {
            XCTAssertEqual($0 as? VectorError, .capacityExceeded)
        }
    }
}
