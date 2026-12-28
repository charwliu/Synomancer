import Metal
import XCTest

import enum GraphicsCore.FillRule

@testable import MVG

// Reference uses the original, unclipped edges in Double. Cut the row at
// every vertex, intersection and pixel side. Within a band all span widths
// are affine, so a midpoint measurement integrates them exactly.
private struct CoverageOracle {
    typealias P = SIMD2<Double>
    struct Edge {
        let a, b: P
        var slope: Double { (b.x - a.x) / (b.y - a.y) }
        func x(_ y: Double) -> Double { a.x + (y - a.y) * slope }
        func active(_ y: Double) -> Bool { min(a.y, b.y) <= y && y < max(a.y, b.y) }
    }
    var path = VectorPath()
    var edges: [Edge] = []
    var cuts: Set<Double> = []
    init(_ rings: [[P]]) {
        for ring in rings {
            path.move(to: Point(ring[0]))
            for p in ring.dropFirst() { path.line(to: Point(p)) }
            path.close()
            for (a, b) in zip(ring, ring.dropFirst() + [ring[0]]) where a.y != b.y {
                let e = Edge(a: a, b: b)
                cuts.formUnion([a.y, b.y])
                for other in edges where other.slope != e.slope {
                    let y = (other.x(0) - e.x(0)) / (e.slope - other.slope)
                    if e.active(y) && other.active(y) { cuts.insert(y) }
                }
                edges.append(e)
            }
        }
    }
    func alpha(_ x: Double, _ y: Double, _ rule: FillRule) -> UInt32 {
        var ys = cuts
        for e in edges where e.slope != 0 {
            for wall in [x, x + 1] { ys.insert(e.a.y + (wall - e.a.x) / e.slope) }
        }
        let rows = ([y] + ys.filter { y < $0 && $0 < y + 1 }.sorted() + [y + 1])
        var area = 0.0
        for (lo, hi) in zip(rows, rows.dropFirst()) {
            let mid = (lo + hi) / 2
            var last = x
            var winding = 0
            for e in edges.filter({ $0.active(mid) }).sorted(by: { $0.x(mid) < $1.x(mid) }) {
                let stop = max(x, min(x + 1, e.x(mid)))
                if rule == .evenOdd ? winding % 2 != 0 : winding != 0 {
                    area += (stop - last) * (hi - lo)
                }
                winding += e.b.y > e.a.y ? 1 : -1
                last = stop
            }
        }
        // Rational half-byte areas (e.g. 1/6 pixel) can straddle the
        // tie after subtracting world coordinates. Resolve in Double.
        let scaled = area * 255
        let half = floor(scaled) + 0.5
        return UInt32((abs(scaled - half) < 1e-11 ? half : scaled).rounded(.toNearestOrEven))
    }
}

extension RenderingTests {
    func testAreaWindingAgainstDoubleGeometry() throws {
        typealias P = CoverageOracle.P
        let renderer = try VectorRenderer()
        let rect = [P(8.25, 8), P(40.25, 8), P(40.25, 40), P(8.25, 40)]
        let inner = [P(8.5, 9), P(38.5, 9), P(38.5, 39), P(8.5, 39)]
        let strip = [P(3, 15.25), P(38, 15.25), P(38, 16.75), P(3, 16.75)]
        let bow = [P(12.25, 12.25), P(20.25, 20.25), P(12.25, 20.25), P(20.25, 12.25)]
        let triangle = [P(5.25, 5.25), P(10.75, 5.25), P(8, 13.5)]
        let inset = [P(5.5, 5.5), P(10.5, 5.5), P(8, 13)]
        let cases = [
            [rect], [rect, rect], [rect, rect, rect], [rect, inner],
            [inner, rect], [rect, Array(rect.reversed())], [strip, strip], [bow], [bow, bow],
            [triangle, inset], [triangle, Array(inset.reversed())],
        ]
        for (index, rings) in cases.enumerated() {
            let oracle = CoverageOracle(rings)
            for rule in [FillRule.nonZero, .evenOdd] {
                var scene = Scene()
                scene.fill(oracle.path, with: .solid(RGBA(1, 0, 1)), rule: rule)
                let image = try renderer.render(scene, width: 48, height: 48, antialiasing: .area)
                var rgba = [UInt32](repeating: 0, count: 48 * 48)
                image.getBytes(&rgba, bytesPerRow: 192, from: MTLRegionMake2D(0, 0, 48, 48), mipmapLevel: 0)
                var clip = Scene()
                clip.beginClip(oracle.path, rule: rule)
                clip.fill(.rect(0, 0, 48, 48), with: .solid(RGBA(1, 0, 1)))
                clip.endClip()
                let clipped = try renderer.render(clip, width: 48, height: 48)
                var pixels = [UInt32](repeating: 0, count: rgba.count)
                clipped.getBytes(
                    &pixels, bytesPerRow: 192, from: MTLRegionMake2D(0, 0, 48, 48), mipmapLevel: 0)
                XCTAssertTrue(rgba == pixels, "clip case \(index) \(rule)")
                for i in rgba.indices {
                    let a = oracle.alpha(Double(i % 48), Double(i / 48), rule)
                    let expected = a * 0x0101_0001
                    if rgba[i] != expected {
                        XCTFail(
                            "case \(index) \(rule) at \(i%48),\(i/48) RGBA \(rgba[i]) vs \(expected), alpha \(rgba[i]>>24) vs \(a)"
                        )
                        break
                    }
                }
            }
        }
    }
}

extension RenderingTests {
    func testStarCrossingsAgainstDoubleGeometry() throws {
        // The resvg fill-rule and clip-rule stars differ by 5 user units
        // vertically. The central crossing falls on a pixel boundary.
        let renderer = try VectorRenderer()
        typealias P = CoverageOracle.P
        let star = [P(250, 37.5), P(375, 437.5), P(50, 187.5), P(450, 187.5), P(125, 437.5)]
        let crossings = [P(296.875, 187.5), P(203.125, 187.5), P(250, 341 + 9.0 / 26),
                         P(326.5503876, 282.4612403), P(173.4496124, 282.4612403)]
        for shift in [0.0, 12.5] {
            let oracle = CoverageOracle([star.map { $0 + P(0, shift) }])
            for rule in [FillRule.nonZero, .evenOdd] {
                var scene = Scene()
                if shift == 0 {
                    scene.beginClip(oracle.path, rule: rule)
                    scene.fill(.rect(0, 0, 500, 500), with: .solid(.white))
                    scene.endClip()
                } else {
                    scene.fill(oracle.path, with: .solid(.white), rule: rule)
                }
                let image = try renderer.render(scene, width: 500, height: 500)
                for point in crossings {
                    let y = floor(point.y + shift)
                    for x in Set([floor(point.x), ceil(point.x) - 1]) {
                        let a = oracle.alpha(x, y, rule)
                        XCTAssertEqual(pixel(image, Int(x), Int(y)), a * 0x0101_0101, "\(rule) \(x),\(y)")
                    }
                }
            }
        }
    }
}
