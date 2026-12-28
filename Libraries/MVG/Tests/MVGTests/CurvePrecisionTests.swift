import Metal
@testable import MVG
import XCTest

extension RenderingTests {
    func testDeviceCurveCoverageAcrossPaints() throws {
        let renderer = try VectorRenderer()
        let image = try renderer.render(Scene(background: .white), width: 64, height: 64)
        let ramp = Gradient([.init(0, RGBA(1, 0, 0)), .init(1, .white)])
        let paints: [Paint] = [
            .solid(.white), .linear(ramp, from: .zero, to: Point(64, 0)),
            .radial(ramp, center: Point(32, 32), radius: 30),
            .sweep(ramp, center: Point(32, 32), startRadians: 0, endRadians: 2 * .pi), .image(0)
        ]
        func pixels(_ path: VectorPath, _ paint: Paint, _ t: Transform, clip: Bool = false) throws -> [UInt32] {
            var scene = Scene()
            if clip {
                scene.beginClip(path, transform: t)
                scene.fill(.rect(0, 0, 64, 64), with: paint)
                scene.endClip()
            } else {
                scene.fill(path, with: paint, transform: t)
            }
            let tex = try renderer.render(scene, width: 64, height: 64, images: [image])
            var data = [UInt32](repeating: 0, count: 4096)
            tex.getBytes(&data, bytesPerRow: 256, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
            return data
        }
        var paths = [11, 12, 15, 24].map {
            VectorPath.ellipse(center: Point(32, 32), radii: Point(repeating: Float($0)))
        }
        paths.append(.rect(4, 4, 56, 56, radius: 25))
        var curve = VectorPath()
        curve.move(to: Point(8, 8))
        curve.cubic(to: Point(56, 8), control1: Point(24, 56), control2: Point(40, 56))
        curve.close()
        paths.append(curve)
        var quad = VectorPath()
        quad.move(to: Point(8, 8))
        quad.quad(to: Point(56, 8), control: Point(32, 80))
        quad.close()
        paths.append(quad)
        for (i, path) in paths.enumerated() {
            for t in [Transform.identity, Transform(0.75, 0.125, -0.25, 0.875, 16, 0)] {
                let white = try pixels(path, paints[0], t)
                XCTAssertTrue(white == (try pixels(path, paints[0], t, clip: true)), "clip \(i)")
                for (j, paint) in paints.enumerated().dropFirst() {
                    let other = try pixels(path, paint, t)
                    let count = zip(white, other).filter { ($0 >> 24) != ($1 >> 24) }.count
                    XCTAssertEqual(count, 0, "path \(i) paint \(j) transform \(t)")
                }
            }
        }

        // x = 8 + 48t, y = 8 + 144t(1-t). Integrate the area under
        // the cubic in each column without using the renderer's flattener.
        let white = try pixels(curve, paints[0], .identity)
        XCTAssertTrue(white == (try pixels(quad, paints[0], .identity)))
        func integral(_ x: Double) -> Double {
            let t = (x - 8) / 48
            return 48 * 144 * t * t * (0.5 - t / 3)
        }
        var peak = 0.0
        for x in 8..<56 {
            let coverage = (0..<64).reduce(0) { $0 + Int(white[$1 * 64 + x] >> 24) }
            let expected = integral(Double(x + 1)) - integral(Double(x))
            peak = max(peak, abs(Double(coverage) / 255 - expected))
        }
        print("Cubic peak column error", peak)
        XCTAssertLessThan(peak, 1.0 / 32)
    }

    func testDeviceCurveBeyondOneHundredChords() throws {
        // x = 960t, y = 2880t(1-t). With just 100 chords the peak
        // column deficit exceeds 0.07 pixel even before quantization.
        let width = 960, height = 720
        var curve = VectorPath()
        curve.move(to: .zero)
        curve.cubic(to: Point(960, 0), control1: Point(320, 960), control2: Point(640, 960))
        curve.close()
        var scene = Scene()
        scene.fill(curve, with: .solid(.white))
        let texture = try VectorRenderer().render(scene, width: width, height: height)
        var data = [UInt32](repeating: 0, count: width * height)
        texture.getBytes(&data, bytesPerRow: 4 * width,
                         from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        var peak = 0.0
        for x in 0..<width {
            let sum = (0..<height).reduce(0) { $0 + Int(data[$1 * width + x] >> 24) }
            let mid = Double(x) + 0.5
            let expected = 3 * mid - (mid * mid + 1.0 / 12) / 320
            peak = max(peak, abs(Double(sum) / 255 - expected))
        }
        print("Large cubic peak column error", peak)
        XCTAssertLessThan(peak, 1.0 / 32)
    }
}
